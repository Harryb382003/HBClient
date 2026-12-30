package HBClient::Errors;
use v5.40;
use common::sense;
use feature         qw(signatures);
use HBClient::Log   qw();
use HBClient::Utils qw(utc_timestamp);

# Codes identify conditions. Only a specific handler can confirm resolution.
my %codes = (
              backup_state_invalid           => 1034,
              configuration_invalid          => 7003,
              backup_checksum_mismatch       => 1033,
              profile_space_low              => 1031,
              profile_probe_failed           => 1032,
              invalid_batch_record           => 1030,
              external_database_modification => 1027,
              checksum_failed                => 1028,
              shutdown_unverified            => 1029,
              initialization_locked          => 1024,
              application_locked             => 1025,
              migration_required             => 1026,
              database_already_open          => 1001,
              database_closed                => 1002,
              database_missing               => 1003,
              database_exists                => 1004,
              database_unsafe                => 1005,
              identity_mismatch              => 1006,
              integrity_failed               => 1007,
              foreign_key_failed             => 1008,
              schema_newer                   => 1009,
              migration_invalid              => 1010,
              backup_missing                 => 1011,
              backup_failed                  => 1012,
              rollback_failed                => 1013,
              database_busy                  => 1014,
              database_full                  => 1015,
              database_readonly              => 1016,
              database_io                    => 1017,
              backup_space_low               => 1018,
              backup_probe_failed            => 1019,
              transaction_required           => 1020,
              transaction_active             => 1021,
              verification_mismatch          => 1022,
              verification_retry_failed      => 1023,
              profile_invalid                => 7001,
              options_invalid                => 7002 );
my %critical = map { $_ => 1 }
    qw(external_database_modification integrity_failed foreign_key_failed rollback_failed identity_mismatch);

sub new ( $class, %options ) {
  return
      bless {
             log      => HBClient::Log->new( %options ),
             handlers => $options{handlers} // {}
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

sub diagnose ( $self, $event ) {
  my @stack;
  for my $frame ( 1 .. 24 ) {
    my ( $package, $file, $line, $sub ) = caller( $frame );
    last unless defined $package;
    next if $package =~ /^HBClient::(?:Errors|Log)$/;
    push @stack, HBClient::Log::clean( "$sub called at $file line $line" );
  }
  my $report = {
    %$event,
    format      => 'hbc.diagnostic.v1',
    recorded_at => utc_timestamp( $event->{timestamp} ),
    todo        => $event->{handler_error}
    ? 'Repair specific handler'
    : 'Investigate unresolved variant or fix origin',
    environment => {
      pid    => $$,
      perl   => "$^V",
      os     => "$^O",
      sqlite => $DBD::SQLite::sqlite_version,

    },
    stack => \@stack,};

  # A missing or broken optional provider must never lose a diagnosis.
  my $extra = eval {
    require HBClient::DEV::Diagnostics;
    HBClient::DEV::Diagnostics::environment();
  };
  if ( ref $extra eq 'HASH' ) {
    for my $field ( qw(commit working_tree) ) {
      if ( defined $extra->{$field} ) {
        $report->{environment}{$field} =
            HBClient::Log::clean( $extra->{$field} );
      }
    }
  } elsif ( $@ !~ /Can't locate HBClient\/DEV\/Diagnostics[.]pm in/ ) {
    $report->{environment}{dev_enrichment} = 'unavailable';
  }
  return $report;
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
  my $message  = HBClient::Log::clean( $args{message} // 'Unknown failure' );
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
  my $handler = $self->{handlers}{$condition};
  my $variant = HBClient::Log::clean( $args{variant} // '' );
  my $id      = HBClient::Log::event_id();
  my $event = {
               format    => 'hbc.error.v1',
               event_id  => $id,
               timestamp => time,
               condition => $condition,
               code      => $codes{$condition} // 9000,
               severity  => $severity,
               scope     => $scope,
               message   => $message,
               source    => HBClient::Log::clean( $args{source} // $source ),
               line      => $args{line} // $line,
               context   => HBClient::Log::context( %args ),
               variant   => $variant,
               dispatch  => $handler ? 'specific' : 'generic',
               handler   => $handler ? $condition : 'diagnose'};
  my $signature = join ' | ', $condition, $event->{context}{operation} // '',
      $event->{source}, $event->{line};

  # Keep distinct variants visible even when reported from one call site.
  my $detail = $message;
  $detail =~ s/\b\d+\b/#/g;
  $signature .= " | " . ( length( $variant ) ? $variant : $detail );
  $event->{signature} = $signature;
  if ( $args{preview} ) { return {%$event, logged => 0, handled => 0}; }

  my $logged = $self->{log}
      ->write_record( 'logs/errors.log', $event, label => 'primary' );
  $event->{handled} = 0;
  if ( $handler ) {
    $event->{specific_handler} = $condition;
    my $success = eval {
      my $decision = $handler->( {%$event, context => {%{$event->{context}}}} );
      unless ( ref $decision eq 'HASH' ) {
        die "Invalid handler result\n";
      }
      for my $field ( qw(action findings) ) {
        if ( defined $decision->{$field} ) {
          $event->{$field} = HBClient::Log::clean( $decision->{$field} );
        }
      }

      # An action, even a successful one, need not resolve this variant.
      my $resolved = $decision->{handled};
      if ( defined $resolved && !ref $resolved && $resolved eq '1' ) {
        $event->{handled} = 1;
      }
      1;
    };
    unless ( $success ) {
      $event->{handler_error}  = HBClient::Log::clean( "$@" );
      $event->{failed_handler} = $condition;
      $event->{handled}        = 0;
    }
  }

  # Generic processing only logs and tallies. Preserve the specific action.
  my $recorded = 1;
  unless ( $event->{handled} ) {
    $event->{dispatch} = 'generic';
    $event->{handler}  = 'diagnose';
    if ( $event->{failed_handler} ) {
      $signature .= ' | handler failure';
      $event->{signature} = $signature;
    }
    $recorded =
        $self->{log}->write_record(
               'DEV/errors.log', $event,
               label   => 'diagnostic',
               sample  => $signature,
               prepare => sub ( $record ) { return $self->diagnose( $record ); }
        );

  }
  $event->{handler_status} =
      $event->{handled}
      ? 'completed'
      : ( $event->{failed_handler} ? 'failed' : 'unresolved' );
  my $outcome = {
    format    => 'hbc.handler.v1',
    timestamp => time,

    map { $_ => $event->{$_} }
        qw(event_id handled specific_handler variant action findings handler dispatch handler_status failed_handler handler_error count)
  };
  my $finished = $self->{log}
      ->write_record( 'logs/errors.log', $outcome, label => 'handler outcome' );
  return {
    %$event,

    logged => $logged && $recorded && $finished ? 1 : 0};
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
    if ( delete $details{already_reported} ) { die $details{message}; }
    my $event = eval { $self->report( %details, operation => $operation ) };
    unless ( $event ) {
      print STDERR "Error reporting failed during $operation\n";
    }
    die $details{message};
  }
  return $result;
}
1;
