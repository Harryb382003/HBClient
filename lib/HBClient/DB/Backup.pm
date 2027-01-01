package HBClient::DB::Core;
use v5.40;
use common::sense;

use DBD::SQLite::Constants qw(SQLITE_OPEN_READONLY);
use Fcntl                  qw(:DEFAULT :flock O_NOFOLLOW);
use feature                qw(signatures);
use File::Temp;
use JSON::PP    ();
use List::Util  qw(min max);
use POSIX       qw(ceil strftime);
use Time::HiRes qw(gettimeofday);

use HBClient::Backup::Inventory;
use HBClient::Backup::Snapshot;
use HBClient::Utils qw(human_bytes);

# Part of HBClient::DB::Core. Load through HBClient::DB::Core for the shared writer and locks.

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
      my $path = $self->_backup_snapshot( $options{clock} );
      if ( $options{as_object} ) {
        return
            HBClient::Backup::Snapshot->new(
                                             path       => $path,
                                             errors     => $self->{errors},
                                             migrations => $self->{migrations}
            );
      }
      return $path;
    } );
}

sub backup_inventory ( $self ) {
  return $self->{errors}->guard(
    'backup inventory',
    sub {
      unless ( $self->{dbh} ) {
        die $self->{errors}->failure( 'database_closed', "Database closed\n" );
      }
      my ( $identity ) = $self->{dbh}
          ->selectrow_array( 'SELECT database_id FROM database_info' );
      return
          HBClient::Backup::Inventory->new(
                                            root        => $self->{root},
                                            expected_id => $identity,
                                            errors      => $self->{errors},
                                            migrations  => $self->{migrations}
          );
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

sub backup_status ( $self ) {
  return
      $self->{errors}->guard(
                           'backup status',
                           sub { return $self->_backup_status( $self->{dbh} ); }
      );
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

sub snapshot_identity ( $class, $path ) {
  my $copy = _connect( $path, SQLITE_OPEN_READONLY );
  my ( $id ) =
      $copy->selectrow_array( 'SELECT database_id FROM database_info' );
  $copy->disconnect;
  return $id;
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
  if ( ( ( stat $directory )[2] & 0777 ) != 0700 && !chmod( 0700, $directory ) )
  {
    die $errors->failure( 'backup_failed', "Cannot secure backup directory\n" );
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
          my $metadata =
              HBClient::Backup::Snapshot->read_metadata( $snapshot,
                                                         $self->{errors} );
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
        my $metadata =
            HBClient::Backup::Snapshot->read_metadata( $snapshot,
                                                       $self->{errors} );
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
        @retire =
            HBClient::Backup::Inventory->excess_paths( \@previous, \%paths,
                                                       $ids, $target );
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
  my $inventory =
      HBClient::Backup::Inventory->new(
                                        root        => $self->{root},
                                        expected_id => $identity,
                                        errors      => $self->{errors},
                                        migrations  => $self->{migrations} );
  my $report    = $inventory->scan;
  my @snapshots = map { $_->path } @{$report->{backups}};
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

# Retirement and confirmed corruption use the same pair boundaries.
sub _retire_snapshot ( $path ) {
  for my $file ( $path, "$path.json" ) {
    my @info = lstat $file;
    unless ( @info && -f _ && $info[3] == 1 ) { return 0; }
  }
  return unlink( $path ) && unlink( "$path.json" );
}
1;
