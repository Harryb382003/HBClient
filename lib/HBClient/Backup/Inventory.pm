package HBClient::Backup::Inventory;
use v5.40;
use common::sense;

use Errno   qw(ENOENT);
use feature qw(signatures);
use File::Spec;

use HBClient::Backup::Snapshot;
use HBClient::Errors;

sub new ( $class, %options ) {
  my $root = $options{root};
  unless ( defined $root && -d $root ) { die "Expected a profile directory\n"; }
  my $directory = $options{directory} // "$root/backups";
  return
      bless {
           directory => File::Spec->rel2abs( $directory ),
           managed   => !defined $options{directory},
           errors => $options{errors} // HBClient::Errors->new( root => $root ),
           expected_id => $options{expected_id},
           migrations  => $options{migrations}
      }, $class;
}

# Include orphaned sidecars in recovery scans. Missing data must remain visible.
sub candidate_names ( $class, $entries ) {
  my %names;
  local $! = 0;
  while ( defined( my $name = readdir $entries ) ) {
    if ( $name =~
         /\A(hbclient-[0-9]{8}-[0-9]{6}-[0-9]{6}\.db)(?:\.json|\.sha256)?\z/ )
    {
      $names{$1} = 1;
    }
  }
  if ( $! ) { die "Backup inventory incomplete: $!\n"; }
  return [ sort keys %names ];
}

sub count ( $self ) { return scalar @{$self->scan->{backups}}; }

# The caller holds the rotation lock and supplies verified paths. The
# publication sequence wins over filesystem dates when clocks change.
sub excess_paths ( $class, $previous, $paths, $ids, $target ) {
  my @available = grep { exists $paths->{$_} } @$ids;
  if ( @available < $target ) {
    die "Waiting for $target available replacements\n";
  }
  my %keep = map { $paths->{$_} => 1 } @available[ 0 .. $target - 1 ];
  return grep { !$keep{$_} } @$previous;
}

sub newest ( $self ) { return $self->scan->{backups}[-1]; }

# Selection is read-only. Only the locked recovery workflow may retire a pair.
sub newest_verified ( $self ) {
  return $self->{errors}->guard(
    'select backup',
    sub {
      my $report     = $self->scan;
      my %identities = map { $_->database_id => 1 } @{$report->{backups}};
      if ( keys %identities > 1 ) {
        die "Multiple database identities. Specify expected_id.\n";
      }
      for my $backup ( reverse @{$report->{backups}} ) {
        if ( eval { $backup->verify } ) {
          return $backup;
        }
      }
      if ( @{$report->{incomplete}} || @{$report->{backups}} ) {
        die "No verifiable backup available\n";
      }
      return undef;
    } );
}

sub oldest ( $self ) { return $self->scan->{backups}[0]; }

# Each inspection is fresh. Discovery checks identity, not the full file digest.
sub scan ( $self ) {
  require HBClient::DB::Core;
  my $errors = $self->{errors};
  return $errors->guard(
    'backup inventory',
    sub {
      my $directory = $self->{directory};
      my $report    = {backups => [], incomplete => []};
      if ( -l $directory ) {
        die $errors->failure( 'backup_failed', "Unsafe backup directory\n" );
      }
      my $entries;
      unless ( opendir( $entries, $directory ) ) {
        if ( $self->{managed} && $!{ENOENT} ) { return $report; }
        die $errors->failure( 'backup_failed',
                              "Backup directory unavailable: $!\n" );
      }
      my $names = __PACKAGE__->candidate_names( $entries );
      closedir $entries;
      for my $name ( @$names ) {
        my $path   = "$directory/$name";
        my $backup = eval {
          HBClient::Backup::Snapshot->new(
                                           path       => $path,
                                           errors     => $errors,
                                           migrations => $self->{migrations} );
        };
        unless ( $backup ) { push @{$report->{incomplete}}, $path; next; }
        if ( defined $self->{expected_id}
             && $self->{expected_id} ne $backup->database_id )
        {
          next;
        }
        unless (
          eval {
            HBClient::DB::Core->snapshot_identity( $path ) eq
                $backup->database_id;
          } )
        {
          push @{$report->{incomplete}}, $path;
          next;
        }
        push @{$report->{backups}}, $backup;
      }
      return $report;
    } );
}
1;
