package HBClient::DB;
use v5.40;
use common::sense;
use feature qw(signatures);
use DBI;
use JSON::PP ();
use Errno    qw(ENOENT);
use Storable ();
use HBClient::Errors;
use HBClient::Config;
use HBClient::Storage;
use HBClient::Utils qw(human_bytes);
use DBD::SQLite::Constants
    qw(SQLITE_OPEN_READONLY SQLITE_OPEN_READWRITE SQLITE_OPEN_CREATE);
use Digest::SHA    qw(sha256_hex);
use File::Basename qw(dirname);
use File::Spec;
use File::Temp;
use Fcntl       qw(:DEFAULT :flock O_NOFOLLOW);
use List::Util  qw(min max);
use POSIX       qw(ceil strftime);
use Time::HiRes qw(gettimeofday);

my $migration_root =
    File::Spec->rel2abs( dirname( __FILE__ ) . '/../../share/migrations' );

sub new ( $class, %options ) {
  my $root   = $options{root};
  my $errors = $options{errors} // HBClient::Errors->new( root => $root );
  return $errors->guard(
    'new',
    sub {
      unless ( defined $root ) {
        die $errors->failure( 'profile_invalid', "Profile root required\n" );
      }
      unless ( -d $root ) {
        die $errors->failure( 'profile_invalid',
                              "Expected an existing profile directory\n" );
      }
      my %settings = %options;
      delete @settings{qw(errors space_probe migrations)};
      my $config = eval { HBClient::Config->new( %settings ) };
      unless ( $config ) {
        die $errors->failure( 'configuration_invalid', "$@" );
      }
      return
          bless {
                 config  => $config,
                 storage =>
                     HBClient::Storage->new(
                                           config      => $config,
                                           space_probe => $options{space_probe},
                                           errors      => $errors
                     ),
                 errors     => $errors,
                 root       => File::Spec->rel2abs( $root ),
                 migrations => $options{migrations} // $migration_root
          }, $class;
    } );
}

sub _connect ( $path, $flags ) {
  my $dbh = DBI->connect(
                          "dbi:SQLite:dbname=$path",
                          '', '',
                          {
                           RaiseError                       => 1,
                           PrintError                       => 0,
                           AutoCommit                       => 1,
                           sqlite_use_immediate_transaction => 1,
                           sqlite_open_flags                => $flags
                          } );
  $dbh->sqlite_busy_timeout( 3000 );
  $dbh->do( 'PRAGMA foreign_keys = ON' );
  return $dbh;
}

sub _validate ( $self, $dbh, $full = 0 ) {
  my $check = $full ? 'integrity_check' : 'quick_check';
  my ( $result ) = $dbh->selectrow_array( "PRAGMA $check" );
  unless ( $result eq 'ok' ) {
    die $self->{errors}
        ->failure( 'integrity_failed', "SQLite check failed: $result\n" );
  }
  if ( $dbh->selectrow_arrayref( 'PRAGMA foreign_key_check' ) ) {
    die $self->{errors}
        ->failure( 'foreign_key_failed', "Foreign key violation\n" );
  }
  my ( $identity ) = $dbh->selectrow_array(
                    'SELECT database_id FROM database_info WHERE singleton=1' );
  unless ( defined $identity && $identity =~ /\A[0-9a-f]{32}\z/ ) {
    die $self->{errors}
        ->failure( 'identity_mismatch', "Invalid database identity\n" );
  }
  my $history = $dbh->selectall_arrayref(
         'SELECT version,name,checksum FROM schema_migrations ORDER BY version',
         {Slice => {}} );
  unless ( @$history ) {
    die $self->{errors}
        ->failure( 'migration_invalid', "Missing migration history\n" );
  }
  my $version = 0;

  for my $record ( @$history ) {
    ++$version;
    my $migration = $self->{plan}[ $version - 1 ];
    unless ( defined $migration ) {
      die $self->{errors}
          ->failure( 'schema_newer', "Database newer than application\n" );
    }
    unless (    $record->{version} == $version
             && $record->{name} eq $migration->{name}
             && $record->{checksum} eq $migration->{checksum} )
    {
      die $self->{errors}->failure( 'migration_invalid',
                                   "Migration history mismatch at $version\n" );
    }
  }
  if ( $self->{supports_backup_state} && $version >= 2 ) {
    $self->_read_backup_state( $dbh );
  }
  return {database_id => $identity, schema_version => $version};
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

sub _require_writer ( $self ) {
  unless ( $self->{dbh} ) {
    die $self->{errors}->failure( 'database_closed', "Database closed\n" );
  }
  unless ( $self->{application_lock} && $self->{owner_pid} == $$ ) {
    die $self->{errors}->failure(
      'database_readonly',
"Write requires application ownership; read-only or inherited connection\n"
    );
  }
}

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

sub in_transaction ( $self ) {
  return defined $self->{transaction_state} ? 1 : 0;
}

# Database methods declare logical work. SQLite row counts include children
# and bookkeeping, so they cannot tell us how many operations to count.
sub _record_operations ( $self, $dbh, %options ) {
  my $operations = $options{operations};
  if ( keys( %options ) != 1 || !exists $options{operations} ) {
    die $self->{errors}->failure( 'options_invalid',
                            "Expected operations as the transaction option\n" );
  }
  unless (    defined $operations
           && !ref $operations
           && $operations =~ /\A(?:0|[1-9][0-9]*)\z/
           && $operations <= 9223372036854775807 )
  {
    die $self->{errors}->failure( 'options_invalid',
                           "Expected a nonnegative integer operation count\n" );
  }
  if ( $operations ) {
    my $updated = $dbh->do(
'UPDATE backup_state SET operation_count=operation_count+? WHERE singleton=1',
      undef, $operations );
    unless ( $updated == 1 ) {
      die $self->{errors}
          ->failure( 'backup_state_invalid', "Missing backup state\n" );
    }
  }
}

sub _read_backup_state ( $self, $dbh, $schedule = 0 ) {
  my $retry_column = $schedule ? ', retry_after_epoch, retry_events' : '';
  my $state = $dbh->selectrow_hashref(
    qq{
 SELECT operation_count, last_backup_operations, last_backup_epoch, last_backup_id,
 operation_count - last_backup_operations AS operations_since_backup $retry_column
 FROM backup_state WHERE singleton=1} );
  unless ( $state ) {
    die $self->{errors}
        ->failure( 'backup_state_invalid', "Missing backup state\n" );
  }
  return $state;
}

sub backup_state ( $self ) {
  return $self->{errors}->guard(
    'backup state',
    sub {
      unless ( $self->{dbh} ) {
        die $self->{errors}->failure( 'database_closed', "Database closed\n" );
      }
      return $self->_read_backup_state( $self->{dbh} );
    } );
}

# Expose only committed state to scheduling. A savepoint can still roll
# back, so even a read of this writer's counters must wait for commit.
sub backup_schedule_input ( $self, $ready = 0 ) {
  return $self->{errors}->guard(
    'backup schedule',
    sub {
      my $dbh = $self->{dbh};
      unless ( $dbh ) {
        die $self->{errors}->failure( 'database_closed', "Database closed\n" );
      }
      if ( $self->{owner_pid} != $$ ) {
        return {blocked_by => 'inherited_connection'};
      }
      unless ( $self->{application_lock} ) {
        return {blocked_by => 'read_only'};
      }
      if ( $self->{incident} ) {
        return {blocked_by => 'external_modification'};
      }
      if ( $self->in_transaction || !$dbh->sqlite_get_autocommit ) {
        return {blocked_by => 'active_transaction'};
      }
      if ( $self->{backup_running} ) {
        return {blocked_by => 'backup_running'};
      }
      my $state = $self->_read_backup_state( $dbh, 1 );

      # Multiple schedulers can share the writer. Only the application
      # knows when reconciliation has finished and new work can begin.
      if ( $ready && !$self->{startup_complete} ) {
        $self->{startup_complete} = 1;
        $self->{backup_events}{startup} = 1;
        if ( $self->{recovering} ) { $self->{backup_events}{recovery} = 1; }
      }
      if ( $self->{recovering} && !$self->{startup_complete} ) {
        return {blocked_by => 'recovery_in_progress'};
      }
      my %events = %{$self->{backup_events}};
      for my $event ( split /,/, delete $state->{retry_events} ) {
        $events{$event} = 1;
      }
      $state->{events} = \%events;
      if ( defined $self->{pending_retry} ) {
        $state->{retry_after_epoch} = $self->{pending_retry};
      }
      unless ( defined $state->{last_backup_epoch} ) {
        ( $state->{created_on} ) = $dbh->selectrow_array(
                     'SELECT created_on FROM database_info WHERE singleton=1' );
        unless ( defined $state->{created_on}
                 && $state->{created_on} =~ /\A[0-9]+\z/ )
        {
          die $self->{errors}->failure( 'backup_state_invalid',
                                "Missing or invalid database creation time\n" );
        }
      }
      return {%$state, config => $self->{config}};
    } );
}

# A failed snapshot may coincide with an unwritable profile. Keep a
# writer-local deadline as a fallback until the database accepts the update.
sub record_backup_retry ( $self, $deadline, $events = "" ) {
  return $self->{errors}->guard(
    'backup retry',
    sub {
      $self->_require_writer;
      if ( $self->in_transaction || $self->{incident} ) {
        die $self->{errors}->failure( 'backup_state_invalid',
                       "Cannot schedule a retry while writes are suspended\n" );
      }
      unless (    defined $deadline
               && !ref $deadline
               && $deadline =~ /\A[0-9]+\z/ )
      {
        die $self->{errors}
            ->failure( 'options_invalid', "Invalid backup retry deadline\n" );
      }
      local $self->{backup_running} = 1;
      $self->{pending_retry} = $deadline;
      $self->_transaction(
        $self->{dbh},
        sub {
          my $updated =
              $self->{dbh}->do(
'UPDATE backup_state SET retry_after_epoch=?, retry_events=? WHERE singleton=1',
            undef, $deadline, $events );
          unless ( $updated == 1 ) {
            die $self->{errors}
                ->failure( 'backup_state_invalid', "Missing backup state\n" );
          }
          return {ok => 1};
        } );
      delete $self->{pending_retry};
      return 1;
    } );
}

# Update the live writer only after publishing both files. A restored
# snapshot predates its own publication, so set its baseline on the stage.
sub _record_backup ( $self, $dbh, $id, $epoch ) {
  my $updated = $dbh->do(
    q{UPDATE backup_state SET
 last_backup_operations=operation_count,last_backup_epoch=?,last_backup_id=? WHERE singleton=1},
    undef, $epoch, $id );
  unless ( $updated == 1 ) {
    die $self->{errors}
        ->failure( 'backup_state_invalid', "Missing backup state\n" );
  }
}

sub transaction ( $self, $work, %options ) {
  if ( $self->in_transaction ) {
    return $self->savepoint( $work, %options );
  }
  return $self->{errors}->guard(
    'transaction',
    sub {
      $self->_require_writer;
      return $self->_transaction( $self->{dbh}, $work, %options );
    } );
}

# Initialization already has an error boundary and may use a staged handle.
# Keep one owner for commit, rollback and the original failure.
sub _transaction ( $self, $dbh, $work, %options ) {
  local $self->{transaction_state} = {dbh => $dbh, sequence => 0};
  my $state = $self->{transaction_state};
  my $result;
  my $completed = eval {
    $dbh->begin_work;

    # DBD::SQLite defers BEGIN until the first statement. Materialize it
    # before a first nested SAVEPOINT can become the outer transaction.
    $dbh->selectrow_array( 'SELECT 1' );
    unless ( $self->{staging} ) { $self->_check_external( $dbh ); }
    $result = $work->();
    if ( exists $state->{failure} ) { die $state->{failure}; }
    $self->_validate_result( $result );
    if ( $dbh->sqlite_get_autocommit ) {
      die "SQLite transaction ended unexpectedly\n";
    }
    if ( $result->{ok} ) {
      if ( keys %options ) {
        $self->_record_operations( $dbh, %options );
      }
      unless ( $dbh->commit ) { die "Commit returned false\n"; }
    }
    1;
  };
  my $failure = $@;
  if ( $completed && $result->{ok} ) { return $result; }

  # A deliberate rejection rolls back too, but is returned to the caller.
  $failure = $state->{failure} // $failure;

  # A failed deferred constraint can reset DBI AutoCommit while SQLite
  # still has pending writes. In that case DBI rollback would be a no-op.
  if ( !$dbh->{AutoCommit} || !$dbh->sqlite_get_autocommit ) {
    my $rolled_back = eval {
      if     ( $dbh->{AutoCommit} ) { $dbh->do( "ROLLBACK" ); }
      elsif  ( !$dbh->rollback )    { die "Rollback returned false\n"; }
      unless ( $dbh->sqlite_get_autocommit ) {
        die "SQLite rollback incomplete\n";
      }
      1;
    };
    unless ( $rolled_back ) {
      my $secondary = "$@";
      delete $self->{dbh};
      eval { $dbh->disconnect };
      delete $self->{application_lock};
      delete $self->{owner_pid};
      my $cause =
            $completed             ? 'record rejected'
          : ref $failure eq 'HASH' ? $failure->{message}
          :                          "$failure";
      eval {
        $self->{errors}->report(
                                 condition => 'rollback_failed',
                                 operation => 'rollback',
                                 message   => $secondary,
                                 cause     => $cause );
      };
      if ( $completed ) { die $secondary; }
    }
  }
  unless ( $completed ) { die $failure; }
  return $result;
}

sub _validate_result ( $self, $result ) {
  unless (    ref $result eq 'HASH'
           && defined $result->{ok}
           && !ref $result->{ok}
           && $result->{ok} =~ /\A[01]\z/ )
  {
    die "Expected transaction result with ok set to 0 or 1\n";
  }
}

sub savepoint ( $self, $work, %options ) {
  my $state = $self->{transaction_state};
  unless ( $state ) {
    return $self->{errors}->guard(
      'savepoint',
      sub {
        die $self->{errors}->failure( 'transaction_required',
                                 "Savepoint requires an active transaction\n" );
      } );
  }
  if ( exists $state->{failure} ) { die $state->{failure}; }
  my $dbh  = $state->{dbh};
  my $name = 'hbc_' . ++$state->{sequence};
  my $result;
  my $completed = eval {
    $dbh->do( "SAVEPOINT $name" );
    $result = $work->();
    if ( exists $state->{failure} ) { die $state->{failure}; }
    $self->_validate_result( $result );
    unless ( $result->{ok} ) {
      $dbh->do( "ROLLBACK TO $name" );
    } elsif ( keys %options ) {
      $self->_record_operations( $dbh, %options );
    }

    # ROLLBACK TO leaves this savepoint on the SQLite stack.
    $dbh->do( "RELEASE $name" );
    1;
  };
  unless ( $completed ) {

    # Even if application code catches this exception, the batch cannot commit.
    $state->{failure} //= $@;
    die $state->{failure};
  }
  return $result;
}

# Keep the incident across restarts. A missing clean-shutdown digest alone
# would allow a structurally valid external edit to pass crash recovery.
sub _external_change ( $self, $reason ) {
  my $failure = $self->{errors}->failure( 'external_database_modification',
    "External database modification: $reason. Writer suspended pending review\n"
  );
  if ( $self->{incident} ) {
    $failure->{already_reported} = 1;
  } else {
    $self->{incident} = 1;
    my $marker;
    unless (
             sysopen(
                      $marker,
                      "$self->{root}/hbclient.db.review",
                      O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600 ) )
    {
      $failure->{message} .= "Could not create review marker: $!\n";
    }
  }
  die $failure;
}

sub _check_external ( $self, $dbh ) {
  if ( $self->{incident} ) { $self->_external_change( 'review required' ); }
  my @current = lstat "$self->{root}/hbclient.db";
  unless ( @current && -f _ && "$current[0]:$current[1]" eq $self->{identity} )
  {
    $self->_external_change( 'database file replaced or missing' );
  }
  my ( $version ) = $dbh->selectrow_array( 'PRAGMA main.data_version' );
  unless ( defined $version ) {
    die $self->{errors}
        ->failure( 'database_io', "Cannot read database version\n" );
  }
  if ( $version != $self->{data_version} ) {
    $self->_external_change(
"unexpected SQLite data version change ($self->{data_version} to $version)"
    );
  }
  return 1;
}

# Idle callers can poll without starting a write transaction.
sub check_external_changes ( $self ) {
  return $self->{errors}->guard(
    'external check',
    sub {
      $self->_require_writer;
      if ( $self->in_transaction ) {
        die $self->{errors}->failure( 'transaction_active',
                                      "Cannot poll inside a transaction\n" );
      }
      return $self->_check_external( $self->{dbh} );
    } );
}

sub _checksum ( $self, $path, $snapshot = 0 ) {
  my $input;
  unless ( sysopen( $input, $path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK )
           && -f $input )
  {
    die $self->{errors}
        ->failure( 'checksum_failed', "Cannot read database: $!\n" );
  }
  my @before = stat $input;
  my $digest = Digest::SHA->new( 256 )->addfile( $input )->hexdigest;
  my @after  = lstat $path;
  unless (    @after
           && -f _
           && "@before[0,1,7,9,10]" eq "@after[0,1,7,9,10]"
           && ( $snapshot || "$after[0]:$after[1]" eq $self->{identity} ) )
  {
    if ( $snapshot ) {
      die $self->{errors}
          ->failure( 'checksum_failed', "Backup changed during checksum\n" );
    }
    $self->_external_change( 'database changed during checksum' );
  }
  return $digest;
}

# Logical size includes committed pages that may still be in the WAL.
sub _database_bytes ( $dbh ) {
  my ( $pages )     = $dbh->selectrow_array( 'PRAGMA page_count' );
  my ( $page_size ) = $dbh->selectrow_array( 'PRAGMA page_size' );
  return $pages * $page_size;
}

sub _require_profile_space ( $self, $operation, $required ) {
  my $assessment =
      $self->{storage}->assess( path => $self->{root}, required => $required );
  if ( $assessment->{allowed} ) { return $assessment->{usable_bytes}; }
  if ( $assessment->{disposition} eq 'INSUFFICIENT_SPACE' ) {
    my $needed = human_bytes( $assessment->{shortfall_bytes}, minimum => 1 );
    die $self->{errors}->failure(
      'profile_space_low',
"Not enough space for database $operation. Please free at least $needed on the profile volume.\n"
    );
  }
  die $self->{errors}->failure(
    'profile_probe_failed',
"Cannot determine available space for database $operation ($assessment->{disposition}).\n"
  );
}

# Publish by hard link, so the verified stage is the only full copy needed.
sub _stage_profile ( $self, $source, $operation ) {
  $self->_require_profile_space( $operation, _database_bytes( $source ) );
  my $stage = File::Temp->new( DIR => $self->{root} );
  $source->sqlite_backup_to_file( $stage->filename );
  return $stage;
}

sub db_create ( $self ) {
  return $self->initialize( create => 1 );
}

sub db_restore ( $self, $path, %options ) {
  if ( grep { $_ ne 'expected_id' } keys %options ) {
    return $self->{errors}->guard(
      'restore',
      sub {
        die $self->{errors}
            ->failure( 'options_invalid', "Unknown restore option\n" );
      } );
  }
  unless ( defined $path && !ref $path && length $path ) {
    return $self->{errors}->guard(
      'restore',
      sub {
        die $self->{errors}
            ->failure( 'backup_missing', "Missing backup path\n" );
      } );
  }
  return
      $self->initialize( restore     => $path,
                         expected_id => $options{expected_id} );
}

# A requested rebuild is distinct from ordinary startup. Only this entry
# point may fall back to a new identity after exhausting the inventory.
sub db_rebuild ( $self, %options ) {
  my $result = eval { $self->initialize( %options, rebuild => 1 ) };
  if ( $result ) { return $result; }
  my $message = "$@";
  return {disposition => 'FAILED', message => $message};
}

# Sidecars are bounded regular files. Missing metadata is allowed only
# for explicit restores. Never repair a mismatch by rewriting its digest.
sub _snapshot_metadata ( $self, $path ) {
  my $errors = $self->{errors};
  my $metadata;
  for my $suffix ( qw(.json .sha256) ) {
    my $sidecar = "$path$suffix";
    my $text;
    my @file = lstat $sidecar;
    if ( !@file && $!{ENOENT} ) { next; }
    my $input;
    unless (    @file
             && -f _
             && $file[7] > 0
             && $file[7] <= 16384
             && sysopen( $input, $sidecar, O_RDONLY | O_NOFOLLOW | O_NONBLOCK )
             && -f $input
             && read( $input, $text, 16385 ) == $file[7] )
    {
      die $errors->failure( 'checksum_failed', "Unreadable backup metadata\n" );
    }
    if ( $suffix eq '.json' ) {
      $metadata = eval { JSON::PP::decode_json( $text ) };
      unless (    ref $metadata eq 'HASH'
               && ( $metadata->{format}         // '' ) eq 'hbclient.backup.v1'
               && ( $metadata->{backup_id}      // '' ) =~ /\A[0-9a-f]{32}\z/
               && ( $metadata->{database_id}    // '' ) =~ /\A[0-9a-f]{32}\z/
               && ( $metadata->{sha256}         // '' ) =~ /\A[0-9a-f]{64}\z/
               && ( $metadata->{size_bytes}     // '' ) =~ /\A[1-9][0-9]*\z/
               && ( $metadata->{schema_version} // '' ) =~ /\A[1-9][0-9]*\z/ )
      {
        die $errors->failure( 'checksum_failed', "Invalid backup metadata\n" );
      }
    } else {
      unless ( $text =~ /\A([0-9a-f]{64})\n?\z/ && !defined $metadata ) {
        die $errors->failure( 'checksum_failed',
                              "Invalid or conflicting backup checksums\n" );
      }
      $metadata = {sha256 => $1};
    }
  }
  return $metadata;
}

sub _open_snapshot ( $self, $path, $metadata, $expected_id ) {
  my $errors = $self->{errors};
  unless ( -f $path && !-l $path ) {
    die $errors->failure( 'backup_missing',
                          "Missing backup or unsafe source\n" );
  }
  if ( -s "$path-wal" || -s "$path-journal" ) {
    die $errors->failure( 'backup_failed',
        "A standalone snapshot is required. Close the source writer first.\n" );
  }
  if ( $metadata ) {
    if (    defined $expected_id
         && defined $metadata->{database_id}
         && $metadata->{database_id} ne $expected_id )
    {
      die $errors->failure( 'identity_mismatch',
                            "Unexpected backup identity\n" );
    }
    my $actual = $self->_checksum( $path, 1 );
    if ( $metadata->{sha256} ne $actual ) {
      die $errors->failure( 'backup_checksum_mismatch',
                            "Backup SHA-256 mismatch\n" );
    }
    if ( defined $metadata->{size_bytes}
         && $metadata->{size_bytes} != -s $path )
    {
      die $errors->failure( 'checksum_failed', "Inconsistent backup size\n" );
    }
  } else {
    my $message =
"Unverified source: no backup checksum. Performing full SQLite validation.\n";
    warn $message;
    $errors->report(
                     condition => 'shutdown_unverified',
                     operation => 'restore',
                     severity  => 'WARNING',
                     message   => $message );
  }
  my $source   = _connect( $path, SQLITE_OPEN_READONLY );
  my $verified = $self->_validate( $source, 1 );
  if (
       ( defined $expected_id && $verified->{database_id} ne $expected_id )
       || (
               defined $metadata
            && defined $metadata->{database_id}
            && (    $metadata->{database_id} ne $verified->{database_id}
                 || $metadata->{schema_version} != $verified->{schema_version} )
       ) )
  {
    die $errors->failure( 'identity_mismatch',
                          "Unexpected backup identity or schema\n" );
  }
  return $source;
}

# Retirement and confirmed corruption use the same pair boundaries.
sub _retire_snapshot ( $path ) {
  for my $file ( $path, "$path.json" ) {
    my @info = lstat $file;
    unless ( @info && -f _ && $info[3] == 1 ) { return 0; }
  }
  return unlink( $path ) && unlink( "$path.json" );
}

sub initialize ( $self, %options ) {
  my $rebuild = $options{rebuild} // 0;
  return $self->{errors}->guard(
    $rebuild ? 'rebuild' : defined $options{restore} ? 'restore' : 'initialize',
    sub {
      if ( $self->{dbh} ) {
        die $self->{errors}
            ->failure( 'database_already_open', "Already open\n" );
      }
      my $read_only = $options{read_only} // 0;
      if (
           $rebuild
           && (
                grep { $_ !~ /\A(?:expected_id|backup_dir|rebuild)\z/ }
                keys %options ) )
      {
        die $self->{errors}
            ->failure( 'options_invalid', "Unknown rebuild option\n" );
      }
      if (
           $rebuild
           && (
                   $options{create}
                || defined $options{restore}
                || $read_only
                || ( defined $options{expected_id}
                     && $options{expected_id} !~ /\A[0-9a-f]{32}\z/ ) ) )
      {
        die $self->{errors}
            ->failure( 'options_invalid', "Invalid rebuild options\n" );
      }
      unless ( $read_only =~ /\A[01]\z/ ) {
        die $self->{errors}
            ->failure( 'options_invalid', "Invalid read_only option\n" );
      }
      if ( $read_only && ( $options{create} || defined $options{restore} ) ) {
        die $self->{errors}->failure( 'database_readonly',
                               "Cannot create or restore in read-only mode\n" );
      }

      # The directory already exists even for a new or read-only profile.
      # Hold it only through startup. Readers may initialize together.
      my $initialization_lock;
      unless ( sysopen( $initialization_lock, $self->{root}, O_RDONLY ) ) {
        die $self->{errors}
            ->failure( 'database_io', "Cannot open profile directory: $!" );
      }
      my $mode = $read_only ? LOCK_SH : LOCK_EX;
      unless ( flock( $initialization_lock, $mode | LOCK_NB ) ) {
        die $self->{errors}->failure( 'initialization_locked',
                             "Cannot acquire profile initialization lock: $!" );
      }

      # Never unlink this file. Replacing the inode would let a second
      # writer lock a different file while the first owner was still active.
      my $application_lock;
      unless ( $read_only ) {
        my $lock_path = "$self->{root}/hbclient.lock";
        unless (
                 sysopen( $application_lock, $lock_path,
                          O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK, 0600 )
                 && -f $application_lock )
        {
          die $self->{errors}->failure( 'database_unsafe',
                                        "Cannot open application lock: $!" );
        }
        unless ( flock( $application_lock, LOCK_EX | LOCK_NB ) ) {
          die $self->{errors}->failure( 'application_locked',
                       "Cannot acquire application lock for this profile: $!" );
        }
      }
      my $path = "$self->{root}/hbclient.db";
      if ( -l $path ) {
        die $self->{errors}
            ->failure( 'database_unsafe', "Refusing database symlink\n" );
      }
      my $creating = $options{create} // 0;
      my $restore  = $options{restore};
      if ( $creating && defined $restore ) {
        die $self->{errors}
            ->failure( 'options_invalid', "Choose create or restore\n" );
      }
      my $fresh = $rebuild || $creating || defined $restore;
      if ( $fresh && -e $path ) {
        die $self->{errors}
            ->failure( 'database_exists', "Database already exists\n" );
      }
      unless ( $fresh || -f $path ) {
        die $self->{errors}->failure( 'database_missing',
                             "Database missing; explicit creation required\n" );
      }

      my $checksum = "$path.sha256";
      my $expected;
      unless ( $read_only ) {
        delete $self->{incident};
        if ( lstat "$path.review" || !$!{ENOENT} ) {
          die $self->{errors}->failure( 'external_database_modification',
                                  "Database requires review before writing\n" );
        }
        if ( lstat $checksum ) {
          my $input;
          unless ( !$fresh
             && -f _
             && sysopen( $input, $checksum, O_RDONLY | O_NOFOLLOW | O_NONBLOCK )
             && -f $input
             && ( stat $input )[3] == 1
             && ( stat $input )[7] == 65
             && read( $input, $expected, 66 ) == 65
             && $expected =~ /\A[0-9a-f]{64}\n\z/ )
          {
            die $self->{errors}->failure( 'checksum_failed',
                                      "Unsafe or invalid database checksum\n" );
          }
          chomp $expected;
        } elsif ( !$!{ENOENT} ) {
          die $self->{errors}->failure( 'checksum_failed',
                                     "Cannot inspect database checksum: $!\n" );
        }
      }

      # Verify the whole migration sequence before changing any data.
      my $directory;
      unless ( opendir( $directory, $self->{migrations} ) ) {
        die $self->{errors}
            ->failure( 'migration_invalid', "Migration directory: $!" );
      }
      my @names = sort grep {/\.sql\z/} readdir $directory;
      closedir $directory;
      unless ( @names ) {
        die $self->{errors}->failure( 'migration_invalid', "No migrations\n" );
      }
      my @plan;
      for my $name ( @names ) {
        unless ( $name =~ /\A(\d{4})_\w+\.sql\z/ && $1 == 1 + @plan ) {
          die $self->{errors}
              ->failure( 'migration_invalid', "Unexpected migration $name\n" );
        }
        my $input;
        unless ( open( $input, '<:raw', "$self->{migrations}/$name" ) ) {
          die $self->{errors}->failure( 'migration_invalid', "$name: $!" );
        }
        local $/;
        my $sql = <$input>;
        unless ( length $sql ) {
          die $self->{errors}
              ->failure( 'migration_invalid', "Empty migration $name\n" );
        }
        push @plan,
            {name => $name, sql => $sql, checksum => sha256_hex( $sql )};
      }
      $self->{plan} = \@plan;
      $self->{supports_retention} =
          @plan >= 5 && $plan[4]{name} eq '0005_backup_retention.sql';

     # Legacy snapshots can predate accounting even when the target supports it.
      $self->{supports_backup_state} =
          @plan >= 2 && $plan[1]{name} eq '0002_backup_state.sql';

   # Build new profiles beside the destination. Publish only after verification.
      my ( $stage, $dbh, $baseline );
      if ( $fresh ) {
        for my $suffix ( qw(-wal -shm -journal) ) {
          if ( -e "$path$suffix" ) {
            die $self->{errors}->failure( 'database_unsafe',
                                          "Stranded SQLite file $suffix\n" );
          }
        }
        my ( $source, $metadata, $rotation_lock );
        if ( $rebuild ) {
          my $directory = $options{backup_dir} // "$self->{root}/backups";
          my $managed   = !defined $options{backup_dir};
          my $deferred  = 0;
          my @candidates;
          my %identities;
          my $entries;
          if ( !opendir( $entries, $directory ) ) {
            unless ( $managed && $!{ENOENT} && !-l $directory ) {
              return {
                      disposition => 'DEFERRED',
                      message     => "Backup directory unavailable: $!"};
            }
          } else {
            if ( -l $directory ) {
              return {
                      disposition => 'DEFERRED',
                      message     => 'Unsafe backup directory'};
            }
            if ( $managed ) {
              unless (
                   sysopen( $rotation_lock, "$directory/.rotation.lock",
                            O_WRONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK, 0600 )
                   && -f $rotation_lock
                   && flock( $rotation_lock, LOCK_EX | LOCK_NB ) )
              {
                return {
                        disposition => 'DEFERRED',
                        message     => 'Backup rotation busy'};
              }
            }
            my %names;
            local $! = 0;
            while ( defined( my $name = readdir $entries ) ) {
              if ( $name =~
/\A(hbclient-[0-9]{8}-[0-9]{6}-[0-9]{6}\.db)(?:\.json|\.sha256)?\z/
                  )
              {
                $names{$1} = 1;
              }
            }
            if ( $! ) {
              return {
                      disposition => 'DEFERRED',
                      message     => 'Backup inventory incomplete'};
            }
            closedir $entries;
            for my $name ( reverse sort keys %names ) {
              my $candidate = "$directory/$name";
              my $info      = eval { $self->_snapshot_metadata( $candidate ) };
              unless ( $info && $info->{database_id} ) {
                $deferred = 1;
                $self->{errors}->report(
                                      condition => 'backup_failed',
                                      operation => 'rebuild',
                                      message => "Incomplete backup pair: $name"
                );
                next;
              }
              $identities{$info->{database_id}} = 1;
              push @candidates, [ $candidate, $info ];
            }
          }
          unless ( defined $options{expected_id} ) {
            if ( keys( %identities ) > 1 ) {
              return {
                 disposition => 'DEFERRED',
                 message => 'Multiple database identities. Specify expected_id.'
              };
            }
          }
          for my $entry ( @candidates ) {
            my ( $candidate, $info ) = @$entry;
            if ( defined $options{expected_id}
                 && $info->{database_id} ne $options{expected_id} )
            {
              next;
            }
            my @before = lstat $candidate;
            $source = eval {
              $self->_open_snapshot( $candidate, $info, $options{expected_id} );
            };
            if ( $source ) {
              $restore  = $candidate;
              $metadata = $info;
              last;
            }
            my $failure = $@;
            my $condition =
                ref $failure eq 'HASH'
                ? $failure->{condition}
                : 'backup_failed';
            if ( !ref $failure
                && $failure =~
                /(?:database disk image is malformed|file is not a database)/i )
            {
              $condition = 'integrity_failed';
            }
            my $corrupt =
                   $condition eq 'backup_checksum_mismatch'
                || $condition eq 'integrity_failed'
                || $condition eq 'foreign_key_failed';
            $self->{errors}->report(
                                    condition => $condition,
                                    operation => 'rebuild',
                                    message   => "Backup rejected: "
                                        . File::Basename::basename( $candidate )
            );
            unless ( $corrupt ) {
              $deferred = 1;
              next;
            }

            # A nominated external directory is always read-only. Only remove a
            # managed pair if both files still match the observed incident.
            if ( $managed ) {
              my $stable = eval {
                my $again = $self->_snapshot_metadata( $candidate );
                my @now   = lstat $candidate;
                @now
                    && -f _
                    && "@before[0,1,7,9,10]" eq "@now[0,1,7,9,10]"
                    && $again->{backup_id} eq $info->{backup_id}
                    && $again->{sha256} eq $info->{sha256}
                    && !-s "$candidate-wal"
                    && !-s "$candidate-journal"
                    && ( $condition ne 'backup_checksum_mismatch'
                      || $self->_checksum( $candidate, 1 ) ne $info->{sha256} );
              };
              if ( $stable && _retire_snapshot( $candidate ) ) {
                $self->{errors}->report(
                                   condition => $condition,
                                   severity  => 'NOTICE',
                                   operation => 'rebuild purge',
                                   message => "Removed confirmed corrupt pair: "
                                       . File::Basename::basename( $candidate )
                );
              } else {
                $deferred = 1;
                $self->{errors}->report(
                          condition => 'backup_failed',
                          operation => 'rebuild',
                          message => "Cannot safely retire rejected backup pair"
                );
              }
            }
          }
          unless ( $source ) {
            if (
                 $deferred
                 || (    keys( %identities )
                      && defined $options{expected_id}
                      && !$identities{$options{expected_id}} ) )
            {
              return {
                    disposition => 'DEFERRED',
                    message => 'Recovery candidates unavailable or unverifiable'
              };
            }
            $creating = 1;
          }
        } elsif ( defined $restore ) {
          $metadata = $self->_snapshot_metadata( $restore );
          $source =
              $self->_open_snapshot( $restore, $metadata,
                                     $options{expected_id} );
        }
        if ( $creating ) {

 # Build the empty schema once. Measure its actual pages before allocating disk.
          $dbh = _connect( ':memory:',
                           SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE );
        } else {
          $stage = $self->_stage_profile( $source, 'restoration' );
          if (    $metadata
               && defined $metadata->{backup_id}
               && defined $metadata->{created} )
          {
            $baseline = $metadata;
          }
          $source->disconnect;
          if (    $metadata
               && $self->_checksum( $restore, 1 ) ne $metadata->{sha256} )
          {
            die $self->{errors}->failure( 'checksum_failed',
                                        "Backup changed during restoration\n" );
          }
          $dbh = _connect( $stage->filename, SQLITE_OPEN_READWRITE );
        }
      } elsif ( $read_only ) {
        $dbh = _connect( $path, SQLITE_OPEN_READONLY );
        $dbh->do( 'PRAGMA query_only = ON' );
      } else {
        $dbh = _connect( $path, SQLITE_OPEN_READWRITE );
      }
      local $self->{staging} = $fresh;
      local $self->{working} = $dbh;
      unless ( $read_only || $fresh ) {
        my @file = lstat $path;
        $self->{identity} = "$file[0]:$file[1]";
        ( $self->{data_version} ) =
            $dbh->selectrow_array( 'PRAGMA main.data_version' );
        if ( defined $expected ) {

          # SQLite has already opened the database and recovered hot journals.
          # An inert rollback journal may legitimately survive a crash.
          if ( -s "$path-wal"
               || $self->_checksum( $path ) ne $expected )
          {
            $self->_external_change(
                       'shutdown checksum mismatch or pending SQLite journal' );
          }
        } else {
          $self->{errors}->report(
                 condition => 'shutdown_unverified',
                 severity  => 'WARNING',
                 operation => 'initialize',
                 message   =>
                     "Missing shutdown checksum. Running full integrity check\n"
          );
        }
      }
      my $version = 0;
      unless ( $creating ) {
        my $status =
            $self->_validate( $dbh, !$read_only && !defined $expected );
        if ( defined $options{expected_id}
             && $status->{database_id} ne $options{expected_id} )
        {
          die $self->{errors}
              ->failure( 'identity_mismatch', "Unexpected profile identity\n" );
        }
        $version = $status->{schema_version};
      }
      if ( $read_only && $version < @plan ) {
        die $self->{errors}->failure( 'migration_required',
                         "Read-only profile requires migration by a writer\n" );
      }

      # A replacement table and rollback journal may each approach
      # the current image size. Fresh creation runs entirely in memory.
      my $migration_base;
      if ( !$creating && $version < @plan && !$read_only ) {
        $migration_base = _database_bytes( $dbh );
        my $peak = 2 * $migration_base;

        # Budget the safety copy on this filesystem only. Restores already
        # have a source snapshot and never make a second one.
        unless ( $fresh ) {
          my $backups = "$self->{root}/backups";
          if ( !-d $backups
               || ( stat $backups )[0] == ( stat $self->{root} )[0] )
          {
            $peak += $migration_base;
          }
        }
        $self->_require_profile_space( 'migration', $peak );
      }
      unless ( $fresh || $read_only ) {
        $self->_check_external( $dbh );
        if ( defined $expected && !unlink( $checksum ) ) {
          die $self->{errors}->failure( 'checksum_failed',
                                     "Cannot consume shutdown checksum: $!\n" );
        }
      }
      if ( $version < @plan ) {
        unless ( $fresh ) {
          my $safety_copy = $self->_backup_snapshot;
          if ( $self->{supports_backup_state} && $version < 2 ) {
            $baseline = $self->_snapshot_metadata( $safety_copy );
          }

          # The safety snapshot may have consumed headroom on this volume.
          $self->_require_profile_space( 'migration', 2 * $migration_base );
        }

        # One transaction protects the entire upgrade, including its history.
        $self->_transaction(
          $dbh,
          sub {
            for my $index ( $version .. $#plan ) {
              my $migration = $plan[$index];
              {
                local $dbh->{sqlite_allow_multiple_statements} = 1;
                $dbh->do( $migration->{sql} );
              }
              $dbh->do(
                     'INSERT INTO schema_migrations VALUES (?,?,?,unixepoch())',
                     undef,
                     $index + 1,
                     $migration->{name},
                     $migration->{checksum} );
            }
            if ( $baseline && $self->{supports_backup_state} ) {
              $self->_record_backup( $dbh, $baseline->{backup_id},
                                     $baseline->{created} );
              $baseline = undef;
            }
            $self->_validate( $dbh, 1 );
            if ( defined $migration_base ) {
              my $growth = max( 0, _database_bytes( $dbh ) - $migration_base );
              $self->_require_profile_space( 'migration', $growth );
            }
            return {ok => 1};
          } );
      }
      if ( $fresh ) {
        if ( $baseline && $self->{supports_backup_state} ) {
          $self->_record_backup( $dbh, $baseline->{backup_id},
                                 $baseline->{created} );
        }
        if ( $creating ) {
          $stage = $self->_stage_profile( $dbh, 'creation' );
          $dbh->disconnect;
          $dbh = _connect( $stage->filename, SQLITE_OPEN_READONLY );
          $self->_validate( $dbh, 1 );
        }
        $dbh->disconnect;

    # Other writers or filesystem allocation overhead may have used the reserve.
    # The stage already occupies disk space. Do not charge for its pages twice.
        $self->_require_profile_space( $creating ? 'creation' : 'restoration',
                                       0 );
        my @file = lstat $stage->filename;
        $self->{identity} = "$file[0]:$file[1]";
        unless ( link( $stage->filename, $path ) ) {
          die $self->{errors}
              ->failure( 'database_io', "Cannot install database: $!" );
        }
        $dbh = _connect( $path, SQLITE_OPEN_READWRITE );
        ( $self->{data_version} ) =
            $dbh->selectrow_array( 'PRAGMA main.data_version' );
      }
      my $status = $self->_validate( $dbh );
      unless ( $read_only ) {
        $self->_check_external( $dbh );
        my $forecast = $self->_check_next_backup( $dbh );

        # A restore may bring retention history from another inventory.
        # Observe changes here, but never remove files during initialization.
        if ( $self->{supports_retention} ) {
          my $policy = $dbh->selectrow_hashref(
                           'SELECT * FROM backup_retention WHERE singleton=1' );
          my $target   = $self->{config}->get( 'backup_qty' );
          my $overfull = $forecast && $forecast->{count} > $target;
          if (    $fresh
               || !$policy
               || $policy->{target} != $target
               || ( $overfull && !$policy->{deferred} ) )
          {
            my $deferred = 0;
            if (    ( $policy && $target < $policy->{target} )
                 || !$forecast
                 || $overfull )
            {
              $deferred = 1;
            }
            $self->_transaction(
              $dbh,
              sub {
                $dbh->do( 'DELETE FROM backup_replacements' );
                $dbh->do(
'INSERT OR REPLACE INTO backup_retention(singleton,target,changed_epoch,deferred) VALUES(1,?,?,?)',
                  undef, $target, time, $deferred );
                return {ok => 1};
              } );
          }
        }
        $self->_check_external( $dbh );
      }

      # Transfer ownership only when startup has fully succeeded. All
      # earlier failures automatically close the lexical lock handles.
      $self->{startup_complete} = 0;
      $self->{recovering}       = $rebuild || defined $restore;
      $self->{backup_events}    = {};
      $self->{application_lock} = $application_lock;
      $self->{dbh}              = $dbh;
      $self->{owner_pid}        = $$;
      if ( $rebuild ) {
        return {
                %$status,
                disposition => $creating ? 'CREATED' : 'RESTORED',
                source      => $restore};
      }
      return $status;
    } );
}

sub verify ( $self ) {
  return $self->{errors}->guard(
    'verify',
    sub {
      unless ( $self->{dbh} ) {
        die $self->{errors}->failure( 'database_closed', "Database closed\n" );
      }
      return $self->_validate( $self->{dbh}, 1 );
    } );
}

# Free pages are reusable. With WAL a smaller logical image does not
# guarantee the filesystem has already recovered those bytes.
sub _maintenance_plan ( $self ) {
  my $dbh = $self->{dbh};
  unless ( $dbh ) {
    die $self->{errors}->failure( 'database_closed', "Database closed\n" );
  }
  my ( $page_size ) = $dbh->selectrow_array( 'PRAGMA main.page_size' );
  my ( $pages )     = $dbh->selectrow_array( 'PRAGMA main.page_count' );
  my ( $free )      = $dbh->selectrow_array( 'PRAGMA main.freelist_count' );
  my ( $mode )      = $dbh->selectrow_array( 'PRAGMA main.journal_mode' );
  my ( $objects ) = $dbh->selectrow_array(
      q{SELECT count(*) FROM main.sqlite_schema WHERE type IN ('table','index')}
  );

  # Estimate statistics storage at one page per table/index plus two
  # fixed pages, doubled for the journal. Recheck actual growth at commit.
  return {
          current_bytes  => $pages * $page_size,
          page_size      => $page_size,
          page_count     => $pages,
          journal_mode   => $mode,
          free_pages     => $free,
          reusable_bytes => $free * $page_size,
          optimize_bytes => 2 * ( $objects + 2 ) * $page_size,
          vacuum_bytes   => 2 * $pages * $page_size,};
}

sub maintenance_status ( $self ) {
  return $self->{errors}->guard(
    'maintenance status',
    sub {
      my $plan = $self->_maintenance_plan;

      # SQLite can reject even the debug preview under query_only.
      # Distinguish unavailable (undef) from a successful empty preview.
      $plan->{optimize_candidates} = undef;
      if (    $self->{application_lock}
           && $self->{owner_pid} == $$
           && !$self->{incident}
           && !$self->in_transaction )
      {
        $self->_check_external( $self->{dbh} );
        $plan->{optimize_candidates} =
            $self->{dbh}->selectcol_arrayref( 'PRAGMA main.optimize=0x10003' );
      }
      for my $operation ( qw(optimize vacuum) ) {
        $plan->{$operation} =
            $self->{storage}->assess( path     => $self->{root},
                                      required => $plan->{$operation . '_bytes'}
            );
      }
      return $plan;
    } );
}

sub database_status ( $self ) {
  return $self->{errors}->guard(
    'database status',
    sub {
      my $plan       = $self->_maintenance_plan;
      my $dbh        = $self->{dbh};
      my $validation = $self->_validate( $dbh );
      my $writer     = $self->{application_lock} && $self->{owner_pid} == $$;
      my $external =
          -e "$self->{root}/hbclient.db.review"
          ? 'review required'
          : 'not checked';
      if ( $writer ) {
        if    ( $self->{incident} ) { $external = 'review required'; }
        elsif ( !$self->in_transaction ) {
          $self->_check_external( $dbh );
          $external = 'unchanged';
        }
      }

      # A missing backup volume must not hide the state of the database.
      my $backup = eval { $self->_backup_status( $dbh ) };
      unless ( $backup ) {
        my $failure = $@;
        $backup = {
                   level  => 'unknown',
                   reason => ref( $failure ) eq 'HASH'
                   ? $failure->{condition}
                   : 'backup_failed'};
      }
      return {
              %$validation, %$plan,
              quick_check      => 'ok',
              writer_owned     => $writer ? 1 : 0,
              external_changes => $external,
              storage => $self->{storage}->status( path => $self->{root} ),
              backup  => $backup};
    } );
}

sub optimize ( $self ) {
  return $self->_maintain( 'optimize' );
}

sub vacuum ( $self ) {
  return $self->_maintain( 'vacuum' );
}

sub _maintain ( $self, $operation ) {
  return $self->{errors}->guard(
    $operation,
    sub {
      $self->_require_writer;
      my $dbh = $self->{dbh};
      if ( $self->in_transaction || !$dbh->sqlite_get_autocommit ) {
        die $self->{errors}->failure( 'transaction_active',
                               "Cannot run $operation during a transaction\n" );
      }
      $self->_check_external( $dbh );
      my $plan     = $self->_maintenance_plan;
      my $required = $plan->{$operation . '_bytes'};
      if ( $operation eq 'vacuum' ) {

        # SQLite owns the VACUUM transaction. Validate first, then recheck
        # capacity and writer identity immediately before the rebuild.
        $self->_validate( $dbh, 1 );
        $self->_require_profile_space( $operation, $required );
        $self->_check_external( $dbh );
        $dbh->do( 'VACUUM main' );
        $self->_check_external( $dbh );
        $self->_validate( $dbh, 1 );
      } else {
        $self->_require_profile_space( $operation, $required );
        $self->_transaction(
          $dbh,
          sub {
            $dbh->do( 'PRAGMA main.optimize=0x10002' );
            my $growth =
                max( 0, _database_bytes( $dbh ) - $plan->{current_bytes} );
            $self->_require_profile_space( $operation, $growth );
            return {ok => 1};
          } );
      }
      my $after = _database_bytes( $dbh );
      return {
              ok              => 1,
              operation       => $operation,
              required_bytes  => $required,
              before_bytes    => $plan->{current_bytes},
              after_bytes     => $after,
              reclaimed_bytes => max( 0, $plan->{current_bytes} - $after )};
    } );
}

sub backup ( $self, %options ) {
  if ( $self->in_transaction ) {
    die $self->{errors}->failure( 'transaction_active',
                                  "Cannot backup during a transaction\n" );
  }
  if ( $self->{backup_running} ) { die "Backup already running\n"; }
  local $self->{backup_running} = 1;
  return $self->{errors}->guard(
    'backup',
    sub {
      $self->_require_writer;
      return $self->_backup_snapshot( $options{clock} );
    } );
}

sub backup_status ( $self ) {
  return
      $self->{errors}->guard(
                           'backup status',
                           sub { return $self->_backup_status( $self->{dbh} ); }
      );
}

sub _backup_status ( $self, $dbh ) {
  unless ( $dbh ) {
    die $self->{errors}->failure( 'database_closed', "Database closed\n" );
  }
  my $directory = "$self->{root}/backups";
  if ( -l $directory || ( -e $directory && !-d $directory ) ) {
    die $self->{errors}
        ->failure( 'backup_failed', "Backup directory unavailable\n" );
  }
  my ( $identity ) =
      $dbh->selectrow_array( 'SELECT database_id FROM database_info' );
  my @snapshots;
  if ( -d $directory ) {
    my $entries;
    unless ( opendir( $entries, $directory ) ) {
      die $self->{errors}->failure( 'backup_failed', "Backup directory: $!" );
    }
    for my $name ( sort readdir $entries ) {
      next unless $name =~ /\Ahbclient-\d{8}-\d{6}-\d{6}\.db\z/;
      my $path = "$directory/$name";
      next if -l $path || !-f $path;

      # Never count or retire a different profile's database.
      my $owned = eval {
        my $metadata = $self->_snapshot_metadata( $path );
        unless (    $metadata
                 && $metadata->{backup_id}
                 && $metadata->{database_id} eq $identity )
        {
          die "Not a managed backup pair\n";
        }
        my $copy = _connect( $path, SQLITE_OPEN_READONLY );
        my ( $id ) =
            $copy->selectrow_array( 'SELECT database_id FROM database_info' );
        $copy->disconnect;
        $id eq $identity;
      };
      if ( $owned ) { push @snapshots, $path; }
    }
    closedir $entries;
  }

  my $retention;
  if ( $self->{supports_retention} && $self->{dbh} ) {
    $retention = $dbh->selectrow_hashref(
'SELECT target,changed_epoch,deferred,(SELECT count(*) FROM backup_replacements) AS replacements FROM backup_retention WHERE singleton=1'
    );
  }

  # Use the destination filesystem even when backups are on another mount.
  my $target = -d $directory ? $directory : $self->{root};

  my $current      = _database_bytes( $dbh );
  my $count        = scalar @snapshots;
  my $sample_count = min( $count, $self->{config}->get( 'backup_qty' ) );
  my $total        = 0;
  for my $offset ( 1 .. $sample_count ) {
    $total += -s $snapshots[ -$offset ];
  }
  my $average = $sample_count ? $total / $sample_count : $current;
  my $missing = $self->{config}->get( 'backup_qty' ) - $sample_count;
  my $forecast =
      ceil( ( $missing + $self->{config}->get( 'space_multiplier' ) ) *
            max( $current, $average ) );
  my $assessment =
      $self->{storage}->assess(
                                path        => $target,
                                required    => $current,
                                anticipated => $forecast );

  # Keep the public backup levels stable. Only measured insufficient space
  # qualifies for early rotation. Unavailable destinations never do.
  my %levels = (
                 NORMAL             => 'normal',
                 WARNING            => 'warning',
                 INSUFFICIENT_SPACE => 'blocked' );
  my $level = $levels{$assessment->{disposition}};
  unless ( defined $level ) {
    die $self->{errors}->failure(
        'backup_probe_failed',
        "Cannot determine available backup space ($assessment->{disposition})\n"
    );
  }
  return {
          %$assessment,
          level         => $level,
          retention     => $retention,
          backups       => \@snapshots,
          count         => $count,
          average_bytes => $average,
          current_bytes => $current};
}

# Startup and post-backup checks are advisory. A failed probe must not
# turn a successful open or a verified snapshot into an apparent failure.
sub _check_next_backup ( $self, $dbh, $status = undef ) {
  my $errors = $self->{errors};
  unless ( $status ) {
    $status = eval { $self->_backup_status( $dbh ) };
    unless ( $status ) {
      my $failure = $@;
      my $message = ref $failure eq 'HASH' ? $failure->{message} : "$failure";
      $errors->report(
                       condition => 'backup_probe_failed',
                       severity  => 'WARNING',
                       operation => 'backup forecast',
                       message   => $message );
      warn "Cannot forecast backup storage: $message\n";
      return;
    }
  }
  if ( $status->{level} eq 'normal' ) { return $status; }
  my $blocked = $status->{level} eq 'blocked';
  my $shortfall =
        $blocked
      ? $status->{shortfall_bytes}
      : $status->{forecast_shortfall_bytes};
  my $needed = human_bytes( $shortfall, minimum => 1 );
  my $message =
      $blocked
      ? 'Not enough space for the next backup'
      : 'Low space for the full backup rotation';
  $message .= ". Please free at least $needed on the backup volume.\n";
  $errors->report(
                   condition => 'backup_space_low',
                   operation => 'backup forecast',
                   severity  => 'WARNING',
                   message   => $message );
  warn $message;
  return $status;
}

sub _backup_snapshot ( $self, $clock = undef ) {
  my $dbh    = $self->{dbh} // $self->{working};
  my $errors = $self->{errors};
  unless ( $dbh ) {
    die $errors->failure( 'database_closed', "Database closed\n" );
  }
  $self->_check_external( $dbh );
  my $directory = "$self->{root}/backups";
  if ( -l $directory || ( !-d $directory && !mkdir( $directory, 0700 ) ) ) {
    die $errors->failure( 'backup_failed', "Backup directory: $!" );
  }
  my $lock;
  unless (
           sysopen( $lock, "$directory/.rotation.lock",
                    O_CREAT | O_WRONLY | O_NOFOLLOW, 0600 )
           && flock( $lock, LOCK_EX | LOCK_NB ) )
  {
    die $errors->failure( 'backup_failed', "Backup rotation unavailable: $!" );
  }
  my $status = $self->_backup_status( $dbh );

  my $deferred = $status->{retention} && $status->{retention}{deferred};

  # Early retirement is a last resort. Never use it to satisfy a forecast.
  my $retired_early = 0;
  if (    $status->{level} eq 'blocked'
       && $self->{config}->get( 'early_rotation' )
       && $self->{config}->get( 'backup_qty' ) >
       $self->{config}->get( 'minimum_retained' )
       && $status->{count} > $self->{config}->get( 'minimum_retained' ) )
  {
    my ( $oldest, @survivors ) = @{$status->{backups}};
    my @original  = lstat $oldest;
    my $shortfall = $status->{shortfall_bytes};

    # Hard links and sparse files can overstate what unlink will free.
    if (    @original
         && -f _
         && $original[3] == 1
         && min( $original[7], $original[12] * 512 ) >= $shortfall )
    {
      my ( $identity ) =
          $dbh->selectrow_array( 'SELECT database_id FROM database_info' );
      my $safe = eval {
        for my $snapshot ( $oldest, @survivors ) {
          my @metadata = lstat $snapshot;
          unless ( @metadata && -f _ && $metadata[3] == 1 ) {
            die "Unsafe backup file\n";
          }
          my $metadata = $self->_snapshot_metadata( $snapshot );
          unless ( $metadata && $metadata->{backup_id} ) {
            die "Missing managed metadata\n";
          }
          my $candidate =
              $self->_open_snapshot( $snapshot, $metadata, $identity );
          $candidate->disconnect;
        }
        1;
      };
      unless ( $safe ) {
        die $errors->failure( 'backup_failed',
           "Early rotation refused: existing backups could not be verified\n" );
      }
      $self->_check_external( $dbh );
      my @current = lstat $oldest;
      unless (    @current
               && -f _
               && $current[3] == 1
               && $original[0] == $current[0]
               && $original[1] == $current[1]
               && _retire_snapshot( $oldest ) )
      {
        die $errors->failure( 'backup_failed',
                              "Cannot safely retire oldest backup\n" );
      }
      $retired_early = 1;
      my $message =
"Early backup rotation: retired $oldest before replacement due to low space.\n";
      $errors->report(
                       condition => 'backup_space_low',
                       operation => 'early rotation',
                       severity  => 'WARNING',
                       message   => $message );
      warn $message;

      # Snapshots or concurrent writes can prevent the expected space gain.
      # Reuse the normal gate exactly once. Never try another retirement.
      $status = $self->_backup_status( $dbh );
    }
  }
  if ( $status->{level} eq 'blocked' ) {
    my $needed = human_bytes( $status->{shortfall_bytes}, minimum => 1 );
    die $errors->failure(
      'backup_space_low',
"Not enough space for the next backup. Please free at least $needed on the backup volume.\n"
    );
  }
  $self->_check_next_backup( $dbh, $status );
  my $stage = File::Temp->new( DIR => $directory );
  $self->_check_external( $dbh );
  $dbh->sqlite_backup_to_file( $stage->filename );
  my $copy     = _connect( $stage->filename, SQLITE_OPEN_READONLY );
  my $verified = $self->_validate( $copy, 1 );
  $copy->disconnect;
  my ( $seconds, $micros ) = gettimeofday();

  if ( defined $clock ) {
    $seconds = $clock->();
    unless ( defined $seconds && !ref $seconds && $seconds =~ /\A[0-9]+\z/ ) {
      die $errors->failure( 'options_invalid', "Invalid backup clock\n" );
    }
  }
  my $stamp = strftime( '%Y%m%d-%H%M%S', gmtime $seconds );
  my $path  = sprintf( '%s/hbclient-%s-%06d.db', $directory, $stamp, $micros );

  my ( $backup_id ) =
      $dbh->selectrow_array( 'SELECT lower(hex(randomblob(16)))' );
  my $manifest = JSON::PP::encode_json(
                              {
                               %$verified,
                               format     => 'hbclient.backup.v1',
                               backup_id  => $backup_id,
                               created    => $seconds,
                               size_bytes => scalar( -s $stage->filename ),
                               sha256 => $self->_checksum( $stage->filename, 1 )
                              } );
  my $companion = File::Temp->new( DIR => $directory );

  unless ( print {$companion} $manifest and $companion->close ) {
    die $errors->failure( 'backup_failed', "Cannot write backup metadata: $!" );
  }
  $self->_check_external( $dbh );

  # Publish metadata first under the rotation lock. An interrupted pair
  # remains detectable rather than being mistaken for a legacy snapshot.
  unless ( link( $companion->filename, "$path.json" ) ) {
    die $errors->failure( 'backup_failed',
                          "Cannot publish backup metadata: $!" );
  }
  unless ( link( $stage->filename, $path ) ) {
    my $failure = "$!";
    unlink "$path.json";
    die $errors->failure( 'backup_failed', "Cannot publish backup: $failure" );
  }

  # A v1 safety copy is published before the scheduling table exists.
  # On a bookkeeping failure leave the pair intact and the old baseline due.
  if ( $self->{supports_backup_state} && $verified->{schema_version} >= 2 ) {
    $self->_transaction(
      $dbh,
      sub {
        $self->_record_backup( $dbh, $backup_id, $seconds );
        if ( $deferred ) {
          $dbh->do( 'INSERT INTO backup_replacements(backup_id) VALUES(?)',
                    undef, $backup_id );
        }
        return {ok => 1};
      } );
  }

  delete $self->{pending_retry};
  $self->{backup_events} = {};

  # A migration safety copy may predate the retention policy. Leave
  # decisions to the initialized writer. Never combine early and bulk removal.
  my $target   = $self->{config}->get( 'backup_qty' );
  my @previous = @{$status->{backups}};
  my $rotate   = @previous >= $target;
  if ( $deferred ) {
    $rotate = $status->{retention}{replacements} + 1 >= $target;
  }
  if ( $self->{dbh} && !$retired_early && $rotate ) {
    my $rotated = eval {

      # Normal rotation checks one pair. Before a bulk purge verify the
      # complete set once, including the replacements we intend to keep.
      my @check = $deferred ? ( @previous, $path ) : ( $previous[0] );
      my ( %paths, %fingerprints );
      for my $snapshot ( @check ) {
        for my $file ( $snapshot, "$snapshot.json" ) {
          my @info = lstat $file;
          unless ( @info && -f _ && ( $snapshot eq $path || $info[3] == 1 ) ) {
            die "Missing or unsafe file $file\n";
          }
          $fingerprints{$file} = join ':', @info[ 0, 1, 7, 9, 10 ];
        }
        my $metadata = $self->_snapshot_metadata( $snapshot );
        unless ( $metadata && $metadata->{backup_id} ) {
          die "Missing metadata for $snapshot\n";
        }
        my $candidate =
            $self->_open_snapshot( $snapshot, $metadata,
                                   $verified->{database_id} );
        $candidate->disconnect;
        my $id = $metadata->{backup_id};
        if ( exists $paths{$id} ) { die "Duplicate backup ID for $snapshot\n"; }
        $paths{$id} = $snapshot;
      }

      my @retire;
      if ( $deferred ) {
        my $ids = $dbh->selectcol_arrayref(
           'SELECT backup_id FROM backup_replacements ORDER BY sequence DESC' );
        my @available = grep { exists $paths{$_} } @$ids;
        if ( @available < $target ) {
          die "Waiting for $target available replacements\n";
        }
        my %keep = map { $paths{$_} => 1 } @available[ 0 .. $target - 1 ];
        @retire = grep { !$keep{$_} } @previous;
      } else {
        push @retire, $previous[0];
      }
      for my $file ( keys %fingerprints ) {
        my @info = lstat $file;
        unless (  @info
               && -f _
               && $fingerprints{$file} eq join( ':', @info[ 0, 1, 7, 9, 10 ] ) )
        {
          die "File changed during verification: $file\n";
        }
      }
      for my $oldest ( @retire ) {
        $self->_check_external( $dbh );
        unless ( _retire_snapshot( $oldest ) ) {
          die "Cannot safely retire $oldest\n";
        }
      }
      if ( $deferred ) {
        $self->_transaction(
          $dbh,
          sub {
            $dbh->do( 'DELETE FROM backup_replacements' );
            $dbh->do(
                   'UPDATE backup_retention SET deferred=0 WHERE singleton=1' );
            return {ok => 1};
          } );
      }
      1;
    };
    unless ( $rotated ) {
      my $failure = $@;
      my $reason  = ref $failure eq 'HASH' ? $failure->{message} : "$failure";
      my $message = "Backup saved but retention deferred: $reason";
      $errors->report(
                       condition => 'backup_failed',
                       severity  => 'WARNING',
                       operation => 'backup retention',
                       message   => $message );
      warn $message;
    }
  }
  $self->_check_next_backup( $dbh );
  return $path;
}

sub close ( $self ) {
  if ( $self->in_transaction ) {
    die $self->{errors}->failure( 'transaction_active',
                                  "Cannot close during a transaction\n" );
  }
  return $self->{errors}->guard(
    'close',
    sub {
      my $dbh = $self->{dbh};
      if ( $dbh ) {
        my $writer  = $self->{application_lock} && $self->{owner_pid} == $$;
        my $path    = "$self->{root}/hbclient.db";
        my $clean   = $writer && !$self->{incident};
        my $checked = eval {
          if ( $clean ) {
            $self->_check_external( $dbh );
            if ( $dbh->selectrow_array( 'PRAGMA journal_mode' ) eq 'wal' ) {
              my ( $busy ) =
                  $dbh->selectrow_array( 'PRAGMA wal_checkpoint(TRUNCATE)' );
              if ( $busy ) {
                die $self->{errors}->failure( 'checksum_failed',
                                              "WAL checkpoint incomplete\n" );
              }
              $self->_check_external( $dbh );
            }
          }
          1;
        };
        my $failure = $@;
        unless ( $dbh->disconnect ) {
          die $self->{errors}->failure( 'database_io', "Disconnect failed\n" );
        }

        # Hold the writer lock through atomic publication, even on error.
        my $lock = delete $self->{application_lock};
        delete $self->{dbh};
        delete $self->{owner_pid};
        unless ( $checked ) { die $failure; }
        if     ( $clean ) {
          my $digest = $self->_checksum( $path );
          my $stage  = File::Temp->new( DIR => $self->{root} );
          if ( -s "$path-wal" ) {
            die $self->{errors}
                ->failure( 'checksum_failed', "WAL remains after shutdown\n" );
          }
          unless ( print {$stage} "$digest\n"
                 and $stage->close && link( $stage->filename, "$path.sha256" ) )
          {
            die $self->{errors}->failure( 'checksum_failed',
                               "Cannot publish clean shutdown checksum: $!\n" );
          }
        }
      }
    } );
}
1;
