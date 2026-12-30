package HBClient::Backup::Snapshot;
use v5.40;
use common::sense;

use Errno   qw(ENOENT);
use Fcntl   qw(:DEFAULT O_NOFOLLOW);
use feature qw(signatures);
use File::Spec;
use JSON::PP ();

use HBClient::Errors;

# Retain manifest values and the migration directory, never a writer handle.
sub new ( $class, %options ) {
  my $errors = $options{errors}
      // HBClient::Errors->new( root => $options{root} );
  return $errors->guard(
    'read backup',
    sub {
      my $path = $options{path};
      unless (    defined $path
               && !ref $path
               && length $path
               && -f $path
               && !-l $path )
      {
        die $errors->failure( 'backup_missing',
                              "Expected a managed backup file\n" );
      }
      $path = File::Spec->rel2abs( $path );
      my $metadata = $class->read_metadata( $path, $errors );
      unless ( $metadata && $metadata->{backup_id} ) {
        die $errors->failure( 'backup_failed',
                              "Expected a managed backup manifest\n" );
      }
      return
          bless {
                 path       => $path,
                 metadata   => $metadata,
                 errors     => $errors,
                 migrations => $options{migrations}
          }, $class;
    } );
}

# A later replacement of either member must not change this object's identity.
sub checked_metadata ( $self ) {
  my $errors  = $self->{errors};
  my $current = __PACKAGE__->read_metadata( $self->{path}, $errors );
  for my $field (
            qw(backup_id database_id schema_version created sha256 size_bytes) )
  {
    unless ( $current
        && ( $current->{$field} // '' ) eq ( $self->{metadata}{$field} // '' ) )
    {
      die $errors->failure( 'backup_failed',
                            "Backup manifest changed: $field\n" );
    }
  }
  return $current;
}

sub checksum ( $self ) { return $self->{metadata}{sha256}; }

sub created ( $self ) { return $self->{metadata}{created}; }

sub database_id ( $self ) { return $self->{metadata}{database_id}; }

sub id ( $self ) { return $self->{metadata}{backup_id}; }

sub open_verified ( $self ) {
  require HBClient::DB::Core;
  my $errors = $self->{errors};
  return $errors->guard(
    'verify backup',
    sub {
      my $current = $self->checked_metadata;
      return
          HBClient::DB::Core->open_backup_reader( $self->{path}, $current,
                                                 $errors, $self->{migrations} );
    } );
}

sub path ( $self ) { return $self->{path}; }

# Sidecars are bounded regular files. Missing metadata is allowed only
# for explicit restores. Never repair a mismatch by rewriting its digest.
sub read_metadata ( $class, $path, $errors ) {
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

sub schema_version ( $self ) { return $self->{metadata}{schema_version}; }

sub size ( $self ) { return $self->{metadata}{size_bytes}; }

sub verify ( $self ) {
  my $reader = $self->open_verified;
  $reader->disconnect;
  return 1;
}
1;
