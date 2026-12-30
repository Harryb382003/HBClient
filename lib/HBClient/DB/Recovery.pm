package HBClient::DB::Core;
use v5.40;
use common::sense;

use DBD::SQLite::Constants qw(SQLITE_OPEN_READONLY);
use Errno                  qw(ENOENT);
use Fcntl                  qw(:DEFAULT :flock O_NOFOLLOW);
use feature                qw(signatures isa);
use File::Basename         ();
use File::Temp;

use HBClient::Backup::Inventory;
use HBClient::Backup::Snapshot;

# Part of HBClient::DB::Core. Load through HBClient::DB::Core for the shared writer and locks.

# A requested rebuild is distinct from ordinary startup. Only this entry
# point may fall back to a new identity after exhausting the inventory.
sub db_rebuild ( $self, %options ) {
  my $result = eval { $self->initialize( %options, rebuild => 1 ) };
  if ( $result ) { return $result; }
  my $message = "$@";
  return {disposition => 'FAILED', message => $message};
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
  unless ( $path isa HBClient::Backup::Snapshot
           || ( defined $path && !ref $path && length $path ) )
  {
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

# Keep the rotation lock alive until the caller has finished staging the source.
sub _recovery_source ( $self, %options ) {
  my ( $source, $metadata, $rotation_lock, $restore, $creating );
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
    my $names =
        eval { HBClient::Backup::Inventory->candidate_names( $entries ) };
    closedir $entries;
    unless ( $names ) {
      return {
              disposition => 'DEFERRED',
              message     => 'Backup inventory incomplete'};
    }
    for my $name ( reverse @$names ) {
      my $candidate = "$directory/$name";
      my $info      = eval {
        HBClient::Backup::Snapshot->read_metadata( $candidate,
                                                   $self->{errors} );
      };
      unless ( $info && $info->{database_id} ) {
        $deferred = 1;
        $self->{errors}->report(
                                 condition => 'backup_failed',
                                 operation => 'rebuild',
                                 message   => "Incomplete backup pair: $name" );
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
              message => 'Multiple database identities. Specify expected_id.'};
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
         message => "Backup rejected: " . File::Basename::basename( $candidate )
    );
    unless ( $corrupt ) {
      $deferred = 1;
      next;
    }

    # A nominated external directory is always read-only. Only remove a
    # managed pair if both files still match the observed incident.
    if ( $managed ) {
      my $stable = eval {
        my $again =
            HBClient::Backup::Snapshot->read_metadata( $candidate,
                                                       $self->{errors} );
        my @now = lstat $candidate;
        @now
            && -f _
            && "@before[0,1,7,9,10]" eq "@now[0,1,7,9,10]"
            && $again->{backup_id} eq $info->{backup_id}
            && $again->{sha256} eq $info->{sha256}
            && !-s "$candidate-wal"
            && !-s "$candidate-journal"
            && (    $condition ne 'backup_checksum_mismatch'
                 || $self->_checksum( $candidate, 1 ) ne $info->{sha256} );
      };
      if ( $stable && _retire_snapshot( $candidate ) ) {
        $self->{errors}->report(
                                 condition => $condition,
                                 severity  => 'NOTICE',
                                 operation => 'rebuild purge',
                                 message   => "Removed confirmed corrupt pair: "
                                     . File::Basename::basename( $candidate ) );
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
              message     => 'Recovery candidates unavailable or unverifiable'};
    }
    $creating = 1;
  }
  return {
          source   => $source,
          metadata => $metadata,
          lock     => $rotation_lock,
          restore  => $restore,
          creating => $creating};
}

# Publish by hard link, so the verified stage is the only full copy needed.
sub _stage_profile ( $self, $source, $operation ) {
  $self->_require_profile_space( $operation, _database_bytes( $source ) );
  my $stage = File::Temp->new( DIR => $self->{root} );
  $source->sqlite_backup_to_file( $stage->filename );
  return $stage;
}
1;
