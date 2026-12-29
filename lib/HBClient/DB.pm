package HBClient::DB;
use v5.40;
use common::sense;
use feature qw(signatures);
use DBI;
use HBClient::Errors;
use DBD::SQLite::Constants
    qw(SQLITE_OPEN_READONLY SQLITE_OPEN_READWRITE SQLITE_OPEN_CREATE);
use Digest::SHA    qw(sha256_hex);
use File::Basename qw(dirname);
use File::Spec;
use File::Temp;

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
      return
          bless {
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
                           RaiseError        => 1,
                           PrintError        => 0,
                           AutoCommit        => 1,
                           sqlite_open_flags => $flags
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
  return {database_id => $identity, schema_version => $version};
}

sub initialize ( $self, %options ) {
  return $self->{errors}->guard(
    defined $options{restore} ? 'restore' : 'initialize',
    sub {
      if ( $self->{dbh} ) {
        die $self->{errors}
            ->failure( 'database_already_open', "Already open\n" );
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
      my $fresh = $creating || defined $restore;
      if ( $fresh && -e $path ) {
        die $self->{errors}
            ->failure( 'database_exists', "Database already exists\n" );
      }
      unless ( $fresh || -f $path ) {
        die $self->{errors}->failure( 'database_missing',
                             "Database missing; explicit creation required\n" );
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

   # Build new profiles beside the destination. Publish only after verification.
      my ( $stage, $dbh );
      if ( $fresh ) {
        for my $suffix ( qw(-wal -shm -journal) ) {
          if ( -e "$path$suffix" ) {
            die $self->{errors}->failure( 'database_unsafe',
                                          "Stranded SQLite file $suffix\n" );
          }
        }
        $stage = File::Temp->new( DIR => $self->{root} );
        $dbh   = _connect( $stage->filename,
                         SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE );
        if ( defined $restore ) {
          unless ( -f $restore ) {
            die $self->{errors}
                ->failure( 'backup_missing', "Missing backup\n" );
          }
          my $source = _connect( $restore, SQLITE_OPEN_READONLY );
          $self->_validate( $source, 1 );
          $dbh->sqlite_backup_from_file( $restore );
          $source->disconnect;
        }
      } else {
        $dbh = _connect( $path, SQLITE_OPEN_READWRITE );
      }
      local $self->{working} = $dbh;
      my $version = 0;
      unless ( $creating ) {
        my $status = $self->_validate( $dbh );
        if ( defined $options{expected_id}
             && $status->{database_id} ne $options{expected_id} )
        {
          die $self->{errors}
              ->failure( 'identity_mismatch', "Unexpected profile identity\n" );
        }
        $version = $status->{schema_version};
      }
      if ( $version < @plan ) {
        unless ( $fresh ) {
          $self->_backup_snapshot;
        }

        # One transaction protects the entire upgrade, including its history.
        $dbh->begin_work;
        eval {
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
          $self->_validate( $dbh, 1 );
          $dbh->commit;
          1;
            }
            or do {
          my $failure = $@;
          unless ( $dbh->{AutoCommit} ) {
            my $rolled_back = eval {
              unless ( $dbh->rollback ) { die "Rollback returned false"; }
              1;
            };
            unless ( $rolled_back ) {
              my $secondary = "$@";
              my $cause =
                  ref $failure eq 'HASH' ? $failure->{message} : "$failure";
              eval {
                $self->{errors}->report(
                                         condition => 'rollback_failed',
                                         operation => 'rollback',
                                         message   => $secondary,
                                         cause     => $cause );
              };
            }
          }
          die $failure;
            };
      }
      if ( $fresh ) {
        $dbh->disconnect;
        unless ( link( $stage->filename, $path ) ) {
          die $self->{errors}
              ->failure( 'database_io', "Cannot install database: $!" );
        }
        $dbh = _connect( $path, SQLITE_OPEN_READWRITE );
      }
      my $status = $self->_validate( $dbh );
      $self->{dbh} = $dbh;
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

sub backup ( $self ) {
  return $self->{errors}->guard( "backup", sub { $self->_backup_snapshot } );
}

sub _backup_snapshot ( $self ) {
  my $dbh = $self->{dbh} // $self->{working};
  unless ( defined $dbh ) {
    die $self->{errors}->failure( 'database_closed', "Database closed\n" );
  }
  my $directory = "$self->{root}/backups";
  unless ( -d $directory ) {
    unless ( mkdir( $directory, 0700 ) ) {
      die $self->{errors}->failure( 'backup_failed', "Backup directory: $!" );
    }
  }
  my $stage = File::Temp->new( DIR => $directory );
  $dbh->sqlite_backup_to_file( $stage->filename );
  my $copy   = _connect( $stage->filename, SQLITE_OPEN_READONLY );
  my $status = $self->_validate( $copy, 1 );
  $copy->disconnect;
  my $path = $stage->filename . '.db';
  unless ( link( $stage->filename, $path ) ) {
    die $self->{errors}
        ->failure( 'backup_failed', "Cannot publish backup: $!" );
  }
  return $path;
}

sub close ( $self ) {
  return $self->{errors}->guard(
    'close',
    sub {
      my $dbh = delete $self->{dbh};
      if ( $dbh ) {
        $dbh->disconnect;
      }
    } );
}
1;
