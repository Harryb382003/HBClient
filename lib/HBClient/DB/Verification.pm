package HBClient::DB::Core;
use v5.40;
use common::sense;

use feature    qw(signatures);
use List::Util qw(max);
use POSIX      qw(ceil);
use Storable   ();

# Part of HBClient::DB::Core. Load through HBClient::DB::Core for the shared writer and locks.

# A single explicit batch has one rollback boundary regardless of size.
sub verified_batch ( $self, $batch, %options ) {
  return $self->_verified_run( $batch, undef, \%options );
}

sub verified_batches ( $self, $datasets, %options ) {
  my $summary =
      $self->_verified_run( $datasets,
                            $self->{config}->get( 'sql_batch_size' ),
                            \%options );

  # Ordinary batched updates are not necessarily an import. Signal only
  # after every batch has returned and there is committed work to protect.
  if ( $options{bulk_import} && $summary->{ok} && @{$summary->{committed}} ) {
    $self->{backup_events}{import} = 1;
  }
  return $summary;
}

# Compare the intended projection, including every ordered manifest entry.
# Return the first differing field per ih. Never log raw metainfo or secrets.
sub _difference ( $expected, $actual, $path ) {
  my $type = ref $expected;
  if ( $type ne ref $actual ) { return "$path: structure differs"; }
  if ( $type eq 'HASH' ) {

   # Only submitted keys are authoritative. A missing key differs from SQL NULL.
    for my $key ( sort keys %$expected ) {
      unless ( exists $actual->{$key} ) { return "$path.$key: missing"; }
      my $difference =
          _difference( $expected->{$key}, $actual->{$key}, "$path.$key" );
      if ( defined $difference ) { return $difference; }
    }
  } elsif ( $type eq 'ARRAY' ) {
    if ( @$expected != @$actual ) {
      return
            "$path: expected "
          . scalar( @$expected )
          . " entries, retrieved "
          . scalar( @$actual );
    }
    for my $index ( 0 .. $#$expected ) {
      my $difference = _difference( $expected->[$index], $actual->[$index],
                                    "$path\[$index\]" );
      if ( defined $difference ) { return $difference; }
    }
  } elsif ( $type ) {
    die "Unsupported verification value\n";
  } elsif ( defined $expected != defined $actual
            || ( defined $expected && $expected ne $actual ) )
  {
    return "$path: value differs";
  }
  return undef;
}

sub _verified_run ( $self, $batch, $limit, $options ) {
  return $self->{errors}->guard(
    'verified batch',
    sub {
      my $count_operations =
          exists $options->{count_operations}
          ? $options->{count_operations}
          : 1;
      unless (    defined $count_operations
               && !ref $count_operations
               && $count_operations =~ /\A[01]\z/ )
      {
        die $self->{errors}
            ->failure( 'options_invalid', "count_operations must be 0 or 1\n" );
      }
      my ( $write, $read, $report ) = @$options{qw(write read report)};
      unless (    ref $batch eq 'HASH'
               && ref $write eq 'CODE'
               && ref $read eq 'CODE' )
      {
        die $self->{errors}->failure( 'options_invalid',
                                 "Expected ih map and write/read callbacks\n" );
      }
      if ( exists $options->{report}
           && ( ref $report ne 'HASH' || $report == $batch ) )
      {
        die $self->{errors}
            ->failure( 'options_invalid', "Expected a separate report hash\n" );
      }
      my $summary = {
                     ok          => 0,
                     batches     => 0,
                     attempts    => 0,
                     committed   => [],
                     rejected    => {},
                     failed      => [],
                     unattempted => []};
      my @remaining = sort keys %$batch;
      my @current;
      my %attempted;
      my $completed = eval {
        $self->_require_writer;
        if ( $self->in_transaction ) {
          die $self->{errors}->failure( 'transaction_active',
                              "Verified batch requires its own transaction\n" );
        }
        my $dbh = $self->{dbh};

   # Classify all input first. Invalid rows never use a batch slot or reach SQL.
        for my $ih ( @remaining ) {
          my $reason;
          my $valid_ih = $ih =~ /\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/;
          unless ( $valid_ih ) {
            $reason = 'Invalid ih';
          } elsif ( ref $batch->{$ih} ne 'HASH' ) {
            $reason = 'Expected a dataset hash';
          } elsif (
                    defined $batch->{$ih}{ih_v2}
                    && (    length( $ih ) != 40
                         || ref $batch->{$ih}{ih_v2}
                         || $batch->{$ih}{ih_v2} !~ /\A[0-9a-f]{64}\z/ ) )
          {
            $reason = 'Invalid hybrid ih_v2';
          } else {
            next;
          }
          $summary->{rejected}{$ih} = $reason;

# Arbitrary malformed keys may contain private data. Keep them in the caller's report only.
          $self->{errors}->report(
                                   condition => 'invalid_batch_record',
                                   operation => 'verified batch',
                                   scope     => 'TORRENT',
                                   variant   => $reason,
                                   message   => $reason,
                                   ih        => ( $valid_ih ? $ih : undef ) );
        }
        @remaining = grep { !exists $summary->{rejected}{$_} } @remaining;

        # Limit capacity probes to this run. Charge estimated allocations
        # against the last measurement until we refresh it.
        my ( $page_size ) = $dbh->selectrow_array( 'PRAGMA page_size' );
        my $budget        = 0;
        my $since_probe   = 0;
        my $measured_at   = 0;
        while ( @remaining ) {
          @current   = splice @remaining, 0, ( $limit // scalar @remaining );
          %attempted = ();
          my @pending = @current;
          for my $attempt ( 1, 2 ) {

            # The projection is not a SQLite row. Allow at least one page
            # per dataset, plus journal/index space and two fixed pages.
            my $growth = 0;
            for my $ih ( @pending ) {
              my $bytes =
                  length( $ih ) + length( Storable::nfreeze( $batch->{$ih} ) );
              $growth += ceil( $bytes / $page_size ) * $page_size;
            }
            my $required = 2 * ( $growth + $page_size );
            if (    $attempt == 2
                 || $since_probe >= 10
                 || time - $measured_at >= 5
                 || $budget < 2 * $required )
            {
              $budget =
                  $self->_require_profile_space( 'bulk import', $required );
              $since_probe = 0;
              $measured_at = time;
            }
            my $before = _database_bytes( $dbh );
            if ( $attempt == 1 ) { ++$summary->{batches}; }
            ++$summary->{attempts};
            my %differences;
            my $result = $self->_transaction(
              $dbh,
              sub {
                for my $ih ( @pending ) {
                  $attempted{$ih} = 1;

                  # A writer must never alter the verification baseline.
                  my $success =
                      $write->( $ih, Storable::dclone( $batch->{$ih} ) );
                  unless (    defined $success
                           && !ref $success
                           && $success eq '1' )
                  {
                    die "Batch write failed for $ih\n";
                  }
                }
                my $rows = $read->( [@pending] );
                unless ( ref $rows eq 'HASH' ) {
                  die "Verification query failed\n";
                }
                my %requested = map { $_ => 1 } @pending;
                for my $ih ( keys %$rows ) {
                  unless ( $requested{$ih} ) {
                    die "Verification returned an unexpected ih\n";
                  }
                }
                for my $ih ( @pending ) {
                  unless ( exists $rows->{$ih} ) {
                    $differences{$ih} = 'missing dataset';
                    next;
                  }
                  my $difference =
                      _difference( $batch->{$ih}, $rows->{$ih}, 'dataset' );
                  if ( defined $difference ) {
                    $differences{$ih} = $difference;
                  }
                }
                if ( keys %differences ) { return {ok => 0}; }

                # A callback may expand a small input into many child rows.
                # Recheck before commit while we can still roll back.
                my $actual_growth = max( 0, _database_bytes( $dbh ) - $before );
                if (    $actual_growth > $growth
                     || $budget < 2 * $required
                     || time - $measured_at >= 5
                     || !@remaining )
                {
                  $budget =
                      $self->_require_profile_space( 'bulk import',
                                                     $actual_growth );
                  $required    = max( $required, $actual_growth );
                  $since_probe = 0;
                  $measured_at = time;
                }
                return {ok => 1};
              },
              operations => $count_operations ? scalar @pending : 0 );
            if ( $result->{ok} ) {
              $budget -= $required;
              ++$since_probe;
              push @{$summary->{committed}}, @pending;
              last;
            }

            # Record evidence after rollback, before a retry could itself fail.
            for my $ih ( sort keys %differences ) {
              $summary->{rejected}{$ih} = $differences{$ih};
              $self->{errors}->report(
                                       condition => 'verification_mismatch',
                                       operation => 'verified batch',
                                       scope     => 'TORRENT',
                                       ih        => $ih,
                                       attempt   => $attempt,
                                       variant   => $differences{$ih},
                                       message   => $differences{$ih} );
            }
            if ( $attempt == 2 ) {
              die $self->{errors}->failure( 'verification_retry_failed',
"Batch verification failed on second attempt; current batch rolled back\n"
              );
            }
            @pending = grep { !exists $differences{$_} } @pending;
            unless ( @pending ) { last; }
          }
          @current = ();
        }
        1;
      };
      my $failure = $@;
      if ( $completed ) {
        if ( !keys( %$batch ) || @{$summary->{committed}} ) {
          $summary->{ok} = 1;
        }
      } else {

      # Preserve earlier commits and confirmed rejections across a failed retry.
      # A write attempted on either pass belongs to the failed transaction.
        for my $ih ( @current, @remaining ) {
          if   ( exists $summary->{rejected}{$ih} ) { next; }
          if   ( $attempted{$ih} ) { push @{$summary->{failed}}, $ih; }
          else                     { push @{$summary->{unattempted}}, $ih; }
        }
      }
      if     ( defined $report ) { %$report = %$summary; }
      unless ( $completed )      { die $failure; }
      return $summary;
    } );
}
1;
