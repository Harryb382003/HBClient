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
# Return the first differing field per dataset. Never log raw metainfo or secrets.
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
      my ( $validate, $write, $read, $report ) =
          @$options{qw(validate write read report)};
      unless (    ref $batch eq 'HASH'
               && ref $validate eq 'CODE'
               && ref $write eq 'CODE'
               && ref $read eq 'CODE' )
      {
        die $self->{errors}->failure( 'options_invalid',
                   "Expected dataset map and validate/write/read callbacks\n" );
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
                     identities  => {},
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
        for my $token ( @remaining ) {
          my $input = $batch->{$token};
          my $reason = $validate->(
                       "$token",
                       ref $input eq 'HASH' ? Storable::dclone( $input ) : undef
          );
          if ( defined $reason && ( ref $reason || !length $reason ) ) {
            die "Expected a rejection reason or undef\n";
          }
          unless ( defined $reason ) {
            if ( ref $batch->{$token} eq 'HASH' ) { next; }
            $reason = 'Expected a dataset hash';
          }
          $summary->{rejected}{$token} = $reason;

# Arbitrary malformed keys may contain private data. Keep them in the caller's report only.
          $self->{errors}->report(
                                   condition => 'invalid_batch_record',
                                   operation => 'verified batch',
                                   scope     => 'RECORD',
                                   variant   => $reason,
                                   message   => $reason );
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
            for my $token ( @pending ) {
              my $bytes =
                  length( $token ) +
                  length( Storable::nfreeze( $batch->{$token} ) );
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

            # Generated keys belong to this attempt only. Publish after commit.
            my ( %differences, %identities );
            my $result = $self->_transaction(
              $dbh,
              sub {
                for my $token ( @pending ) {
                  $attempted{$token} = 1;

                  # A writer must never alter the verification baseline.
                  my $identity = $write->( "$token",
                                         Storable::dclone( $batch->{$token} ) );
                  unless (    ref $identity eq 'HASH'
                           && keys %$identity
                           && !grep { !defined $_ } values %$identity )
                  {
                    die "Expected a nonempty record identity\n";
                  }
                  $identities{$token} = Storable::dclone( $identity );
                }
                my $rows = $read->( Storable::dclone( \%identities ) );
                unless ( ref $rows eq 'HASH' ) {
                  die "Verification query failed\n";
                }
                my %requested = map { $_ => 1 } @pending;
                for my $token ( keys %$rows ) {
                  unless ( $requested{$token} ) {
                    die "Verification returned an unexpected dataset\n";
                  }
                }
                for my $token ( @pending ) {
                  unless ( exists $rows->{$token} ) {
                    $differences{$token} = 'missing dataset';
                    next;
                  }
                  my $difference =
                      _difference( $batch->{$token}, $rows->{$token},
                                   'dataset' );
                  if ( defined $difference ) {
                    $differences{$token} = $difference;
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
              @{$summary->{identities}}{@pending} = @identities{@pending};
              last;
            }

            # Record evidence after rollback, before a retry could itself fail.
            for my $token ( sort keys %differences ) {
              $summary->{rejected}{$token} = $differences{$token};
              $self->{errors}->report(
                                       condition => 'verification_mismatch',
                                       operation => 'verified batch',
                                       scope     => 'RECORD',
                                       record_identity => $identities{$token},
                                       attempt         => $attempt,
                                       variant         => $differences{$token},
                                       message         => $differences{$token}
              );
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
        for my $token ( @current, @remaining ) {
          if ( exists $summary->{rejected}{$token} ) { next; }
          if ( $attempted{$token} ) { push @{$summary->{failed}}, $token; }
          else                      { push @{$summary->{unattempted}}, $token; }
        }
      }
      if     ( defined $report ) { %$report = %$summary; }
      unless ( $completed )      { die $failure; }
      return $summary;
    } );
}
1;
