package HBClient::DB::Core;
use v5.40;
use common::sense;

use Digest::SHA qw(sha256_hex);
use feature     qw(signatures);

# Part of HBClient::DB::Core. Load through HBClient::DB::Core for the shared writer and locks.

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

sub _migration_plan ( $self ) {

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
    push @plan, {name => $name, sql => $sql, checksum => sha256_hex( $sql )};
  }
  $self->{plan} = \@plan;
  $self->{supports_retention} =
      @plan >= 5 && $plan[4]{name} eq '0005_backup_retention.sql';

  # Legacy snapshots can predate accounting even when the target supports it.
  $self->{supports_backup_state} =
      @plan >= 2 && $plan[1]{name} eq '0002_backup_state.sql';

  return @plan;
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
1;
