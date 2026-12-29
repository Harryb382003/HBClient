package HBClient::Errors;
use v5.40;
use common::sense;
use feature               qw(signatures);
use HBClient::Diagnostics qw();
use File::Spec;

# A known condition may need only an audit entry. Unclassified exceptions
# and broken handlers always go to developer diagnostics.
my %codes = (
              database_already_open => 1001,
              database_closed       => 1002,
              database_missing      => 1003,
              database_exists       => 1004,
              database_unsafe       => 1005,
              identity_mismatch     => 1006,
              integrity_failed      => 1007,
              foreign_key_failed    => 1008,
              schema_newer          => 1009,
              migration_invalid     => 1010,
              backup_missing        => 1011,
              backup_failed         => 1012,
              rollback_failed       => 1013,
              database_busy         => 1014,
              database_full         => 1015,
              database_readonly     => 1016,
              database_io           => 1017,
              profile_invalid       => 7001,
              options_invalid       => 7002 );
my %critical = map { $_ => 1 }
    qw(integrity_failed foreign_key_failed rollback_failed identity_mismatch);

sub new ( $class, %options ) {
  my $limit = $options{max_bytes} // 10485760;
  unless ( $limit =~ /\A[1-9][0-9]*\z/ ) { die "Invalid log size\n"; }
  my $root = $options{root};
  if   ( defined $root && -d $root ) { $root = File::Spec->rel2abs( $root ) }
  else                               { $root = undef }
  return
      bless {
             root     => $root,
             limit    => $limit,
             handlers => $options{handlers} // {},
             seen     => {},
             order    => []
      }, $class;
}

# Keep the caller's decision to die explicit. Carry the original location
# across eval boundaries without parsing our own human-readable messages.
sub failure ( $self, $condition, $message ) {
  my ( undef, $source, $line ) = caller;
  return {
          condition => $condition,
          message   => $message,
          source    => $source,
          line      => $line};
}

sub report ( $self, %args ) {
  local ( $@, $!, $? );
  if ( $self->{busy} ) { die "Recursive error handler invocation\n"; }
  local $self->{busy} = 1;
  my ( undef, $source, $line ) = caller;
  my $condition = $args{condition} // 'unexpected';
  unless ( $condition =~ /\A[a-z][a-z0-9_]{0,63}\z/ ) {
    $condition = 'unexpected';
  }
  my $message =
      HBClient::Diagnostics::clean( $args{message} // 'Unknown failure' );
  my $severity = $args{severity}
      // ( $critical{$condition} ? 'CRITICAL' : 'ERROR' );
  unless ( $severity =~ /\A(?:NOTICE|WARNING|ERROR|CRITICAL)\z/ ) {
    $severity = 'ERROR';
  }
  my $scope = $args{scope} // 'SERVICE';
  unless ( $scope =~
           /\A(?:RECORD|FILE|TORRENT|TASK|BATCH|VOLUME|SERVICE|APPLICATION)\z/ )
  {
    $scope = 'SERVICE';
  }
  my $known = exists $codes{$condition} || exists $self->{handlers}{$condition};
  my $id    = HBClient::Diagnostics::event_id();
  my $event = {
             format    => 'hbc.error.v1',
             event_id  => $id,
             timestamp => time,
             condition => $condition,
             code      => $codes{$condition} // 9000,
             severity  => $severity,
             scope     => $scope,
             message   => $message,
             source => HBClient::Diagnostics::clean( $args{source} // $source ),
             line   => $args{line} // $line,
             context  => HBClient::Diagnostics::context( %args ),
             dispatch => $known ? 'specific' : 'generic',
             handler  => $known ? $condition : 'diagnose'};
  my $signature = join ' | ', $condition, $event->{context}{operation} // '',
      $event->{source}, $event->{line};
  unless ( $known ) {
    my $detail = $message;
    $detail =~ s/\b\d+\b/#/g;
    $signature .= " | $detail";
  }
  $event->{signature} = $signature;
  if ( $args{preview} ) { return {%$event, logged => 0, handled => 0}; }

  my $root = $self->{root};
  unless ( defined $root ) {
    print STDERR "$id $condition: $message\n";
    return {%$event, logged => 0, handled => 0};
  }
  my $file   = "$root/logs/errors.log";
  my $logged = eval {
    HBClient::Diagnostics::append_record( $file, $event, $self->{limit} );
  };
  unless ( $logged ) { print STDERR "$id primary log failed: $message\n"; }

  my $decision;
  if ( $known ) {
    my $handler = $self->{handlers}{$condition};
    my $success = eval {
      $decision =
            $handler
          ? $handler->( {%$event, context => {%{$event->{context}}}} )
          : {action => 'record_only'};
      unless ( ref $decision eq 'HASH' && defined $decision->{action} ) {
        die "Invalid handler result\n";
      }
      1;
    };
    unless ( $success ) {
      $event->{handler_error}  = HBClient::Diagnostics::clean( "$@" );
      $event->{failed_handler} = $condition;
      $event->{dispatch}       = 'generic';
      $event->{handler}        = 'diagnose';
      $decision                = undef;
    }
  }
  my $handled = 1;
  unless ( $decision ) {

    # Bound memory and diagnostic volume. Keep each primary occurrence and
    # periodically sample repeated faults, even for a long-running client.
    unless ( exists $self->{seen}{$signature} ) {
      if ( @{$self->{order}} >= 512 ) {
        my $oldest = shift @{$self->{order}};
        delete $self->{seen}{$oldest};
      }
      push @{$self->{order}}, $signature;
      $self->{seen}{$signature} = {first_seen => time, count => 0};
    }
    my $summary = $self->{seen}{$signature};
    $event->{count}      = ++$summary->{count};
    $event->{first_seen} = $summary->{first_seen};
    if (    !$summary->{last_report}
         || time - $summary->{last_report} >= 3600
         || $summary->{count} % 100 == 0 )
    {
      $event->{occurrences} = $summary->{count} - ( $summary->{reported} // 0 );
      $handled = eval {
        HBClient::Diagnostics::diagnose( $root, $event, $self->{limit} );
      };
      if ( $handled ) {
        $summary->{last_report} = time;
        $summary->{reported}    = $summary->{count};
      } else {
        print STDERR "$id diagnostic log failed: $message\n";
      }
    }
    $decision = {action => 'record_only'};
  }
  $event->{handler_status} = $handled ? 'completed' : 'failed';
  my $outcome = {
    format    => 'hbc.handler.v1',
    timestamp => time,
    action    => HBClient::Diagnostics::clean( $decision->{action} ),
    map { $_ => $event->{$_} }
        qw(event_id handler dispatch handler_status failed_handler handler_error count)
  };
  my $finished = eval {
    HBClient::Diagnostics::append_record( $file, $outcome, $self->{limit} );
  };
  unless ( $finished ) { print STDERR "$id handler outcome log failed\n"; }
  return {
          %$event,
          action  => $outcome->{action},
          handled => $handled             ? 1 : 0,
          logged  => $logged && $finished ? 1 : 0};
}

# The outer operation reports once, including failures in nested backups.
sub guard ( $self, $operation, $work ) {

  my $result  = eval { $work->() };
  my $failure = $@;
  if ( ref $failure || length $failure ) {
    my %details;
    if ( ref $failure eq 'HASH' && exists $failure->{condition} ) {
      %details = %$failure;
    } else {
      my $message = "$failure";
      $details{message} = $message;
      if ( $message =~ / at (.+?) line (\d+)/ ) {
        @details{qw(source line)} = ( $1, $2 );
      }

      # Only classify external SQLite exceptions by text.
      if ( $message =~ /DB[DI]/ ) {
        if ( $message =~
           /not a database|malformed database|database disk image is malformed/i
            )
        {
          $details{condition} = 'integrity_failed';
        } elsif ( $message =~ /database is locked/i ) {
          $details{condition} = 'database_busy';
        } elsif ( $message =~ /database or disk is full/i ) {
          $details{condition} = 'database_full';
        } elsif ( $message =~ /readonly database/i ) {
          $details{condition} = 'database_readonly';
        } elsif ( $message =~ /disk I\/O error/i ) {
          $details{condition} = 'database_io';
        }
      }
    }
    my $event = eval { $self->report( %details, operation => $operation ) };
    unless ( $event ) {
      print STDERR "Error reporting failed during $operation\n";
    }
    die $details{message};
  }
  return $result;
}
1;
