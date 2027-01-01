package HBClient::DB::Core;
use v5.40;
use common::sense;

use DBD::SQLite::Constants
    qw(SQLITE_OPEN_READONLY SQLITE_OPEN_READWRITE SQLITE_OPEN_CREATE);
use DBI;
use Digest::SHA    ();
use Errno          qw(ENOENT);
use Fcntl          qw(:DEFAULT :flock O_NOFOLLOW);
use feature        qw(signatures isa);
use File::Basename qw(dirname);
use File::Spec;
use File::Temp;
use List::Util qw(max);

use HBClient::Backup::Snapshot;
use HBClient::Config;
use HBClient::DB::Backup       ();
use HBClient::DB::Maintenance  ();
use HBClient::DB::Recovery     ();
use HBClient::DB::Schema       ();
use HBClient::DB::SQL          ();
use HBClient::DB::Transaction  ();
use HBClient::DB::Verification ();
use HBClient::Errors;
use HBClient::Storage;
use HBClient::Utils qw(human_bytes);

my $migration_root =
    File::Spec->rel2abs( dirname( __FILE__ ) . '/../../../share/migrations' );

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

sub db_create ( $self ) {
  return $self->initialize( create => 1 );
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

      # Existing writable profiles may predate plaintext credential storage.
      if ( !$fresh && !$read_only && ( ( stat $path )[2] & 0777 ) != 0600 ) {
        my $file;
        unless (    sysopen( $file, $path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK )
                 && -f $file
                 && ( stat $file )[3] == 1
                 && chmod( 0600, $file ) )
        {
          die $self->{errors}->failure( 'database_unsafe',
                                       "Cannot secure database permissions\n" );
        }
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

      my @plan = $self->_migration_plan;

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
          my $selection = $self->_recovery_source( %options );
          if ( $selection->{disposition} ) { return $selection; }
          ( $source, $metadata, $rotation_lock, $restore, $creating ) =
              @$selection{qw(source metadata lock restore creating)};
        } elsif ( defined $restore ) {
          if ( $restore isa HBClient::Backup::Snapshot ) {
            $metadata = $restore->checked_metadata;
            $restore  = $restore->path;
          } else {
            $metadata =
                HBClient::Backup::Snapshot->read_metadata( $restore,
                                                           $self->{errors} );
          }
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
            $baseline =
                HBClient::Backup::Snapshot->read_metadata( $safety_copy,
                                                           $self->{errors} );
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

# Verification needs migration history, never a live profile or writer lock.
sub open_backup_reader ( $class, $path, $metadata, $errors, $migrations ) {
  my $reader =
      bless {errors => $errors, migrations => $migrations // $migration_root},
      $class;
  $reader->_migration_plan;
  return $reader->_open_snapshot( $path, $metadata, $metadata->{database_id} );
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

# Logical size includes committed pages that may still be in the WAL.
sub _database_bytes ( $dbh ) {
  my ( $pages )     = $dbh->selectrow_array( 'PRAGMA page_count' );
  my ( $page_size ) = $dbh->selectrow_array( 'PRAGMA page_size' );
  return $pages * $page_size;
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
1;
