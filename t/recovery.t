use v5.40;
use common::sense;
use feature qw(signatures);
use Test::More;
use File::Temp qw(tempdir);
use File::Copy qw(copy);
use JSON::PP   qw(decode_json);
use HBClient::DB::Core;

local $ENV{HOME} = tempdir( CLEANUP => 1 );

sub contents ( $path ) {
  open my $input, '<:raw', $path or die $!;
  local $/;
  return scalar <$input>;
}

sub copy_pair ( $path, $directory ) {
  my $target = "$directory/" . File::Basename::basename( $path );
  for my $suffix ( '', '.json' ) {
    copy( "$path$suffix", "$target$suffix" ) or die $!;
  }
  return $target;
}

sub damage ( $path ) {
  open my $output, '>>:raw', $path or die $!;
  print {$output} 'damage';
  close $output or die $!;
}

my $root     = tempdir( CLEANUP => 1 );
my $db       = HBClient::DB::Core->new( root => $root );
my $original = $db->db_create;
my $id       = $original->{database_id};
like $id, qr/^[0-9a-f]{32}$/, 'create assigns identity';
$db->{dbh}->do( 'CREATE TABLE records(n INTEGER)' );
my @snapshots;
for my $n ( 1 .. 4 ) {
  $db->{dbh}->do( 'INSERT INTO records VALUES(?)', undef, $n );
  push @snapshots, $db->backup;
}
$db->close;
my ( $retired, $oldest, $middle, $newest ) = @snapshots;
ok !-e $retired && !-e "$retired.json", 'rotation retires the pair';
my %ids;
for my $file ( $oldest, $middle, $newest ) {
  my $meta = decode_json( contents( "$file.json" ) );
  is $meta->{database_id}, $id, 'lineage retained';
  is $meta->{sha256}, Digest::SHA::sha256_hex( contents( $file ) ),
      'independent SHA-256 matches';
  $ids{$meta->{backup_id}}++;
}
is scalar( keys %ids ), 3, 'independent backup identities';
my $target    = tempdir( CLEANUP => 1 );
my $manual    = HBClient::DB::Core->new( root => $target );
my $untouched = contents( $middle );
is_deeply $manual->db_restore( $middle, expected_id => $id ), $original,
    'restore selected snapshot';
is scalar $manual->{dbh}->selectrow_array( 'SELECT COUNT(*) FROM records' ), 3,
    'selected older state';
$manual->{dbh}->do( 'DELETE FROM records' );
$manual->close;
is contents( $middle ), $untouched, 'source untouched';
eval { $manual->db_create };
like $@, qr/already exists/, 'create refuses existing database';
eval { $manual->db_restore( $oldest ) };
like $@, qr/already exists/, 'restore refuses existing database';
is $manual->db_rebuild->{disposition}, 'FAILED',
    'no destructive rebuild over active files';

my $manual_root = tempdir( CLEANUP => 1 );
my $loose       = "$manual_root/loose.db";
copy( $oldest, $loose ) or die $!;
my $restore = HBClient::DB::Core->new( root => $manual_root );
eval { $restore->db_restore( "$loose.missing" ) };
like $@, qr/Missing backup/, 'missing nominated source fails';
eval { $restore->db_restore( $middle, expected_id => '0' x 32 ) };
like $@, qr/identity/, 'wrong identity rejected';
my $sidecar = "$loose.sha256";
open my $sha, '>', $sidecar or die $!;
print {$sha} 'a' x 64, "\n";
close $sha;
eval { $restore->db_restore( $loose ) };
like $@, qr/SHA-256 mismatch/, 'standalone digest enforced';
ok -f $loose && -f $sidecar && !-e "$manual_root/hbclient.db",
    'no fallback or deletion';
unlink $sidecar or die $!;
my $warning = '';
{
  local $SIG{__WARN__} = sub { $warning .= shift; };
  is_deeply $restore->db_restore( $loose ), $original, 'manual legacy restore';
}
like $warning, qr/no backup checksum/, 'legacy source warning';
$restore->close;

for my $case (
              qw(newest skip exhausted incomplete mixed unavailable empty low) )
{
  subtest $case => sub {
    my $profile = tempdir( CLEANUP => 1 );
    my $dir     = "$profile/backups";
    mkdir $dir or die $!;
    my $engine = HBClient::DB::Core->new(
               root        => $profile,
               space_probe =>
                   sub { return ( 100000000, $case eq 'low' ? 0 : 100000000 ); }
    );
    my %options = ( expected_id => $id );
    my @copies;
    unless ( $case eq 'empty' || $case eq 'unavailable' ) {
      @copies = map { copy_pair( $_, $dir ) } ( $oldest, $middle, $newest );
    }
    if ( $case eq 'skip' ) { damage( $copies[2] ); damage( $copies[1] ); }
    if ( $case eq 'exhausted' ) {
      for my $path ( @copies ) { damage( $path ); }
    }
    if ( $case eq 'incomplete' ) {
      for my $path ( @copies ) { unlink "$path.json" or die $!; }
    }
    if ( $case eq 'mixed' ) {
      my $foreign = HBClient::DB::Core->new( root => tempdir( CLEANUP => 1 ) );
      $foreign->db_create;
      my $foreign_copy = copy_pair( $foreign->backup, $dir );
      $foreign->close;
      is $engine->db_rebuild->{disposition}, 'DEFERRED', 'ambiguous lineage';
      ok -f $foreign_copy, 'foreign snapshot preserved';
    }
    if ( $case eq 'unavailable' ) { $options{backup_dir} = "$dir/offline"; }
    my $result = $engine->db_rebuild( %options );
    if ( $case eq 'incomplete' || $case eq 'unavailable' || $case eq 'low' ) {
      is $result->{disposition}, $case eq 'low' ? 'FAILED' : 'DEFERRED',
          'unsafe recovery blocked';
      ok !-e "$profile/hbclient.db", 'no unintended empty database';
      for my $copy ( @copies ) { ok -f $copy, 'source preserved'; }
      return;
    }
    if ( $case eq 'empty' || $case eq 'exhausted' ) {
      is $result->{disposition},   'CREATED', 'fresh fallback';
      isnt $result->{database_id}, $id,       'fresh identity';
    } else {
      is $result->{disposition}, 'RESTORED', 'backup restored'
          or diag explain $result;
      is $result->{database_id}, $id, 'lineage retained';
      is
          scalar $engine->{dbh}
          ->selectrow_array( 'SELECT count(*) FROM records' ),
          $case eq 'skip' ? 2 : 4, 'newest verified data';
    }
    if ( $case eq 'skip' || $case eq 'exhausted' ) {
      for my $path ( @copies[ 1, 2 ] ) {
        ok !-e $path && !-e "$path.json", 'corrupt pair purged';
      }
    }
    $engine->close;
    is $engine->initialize->{database_id}, $result->{database_id},
        'reopens after clean close';
    $engine->close;
  };
}
subtest 'separate recovery directory' => sub {
  my $source_dir = tempdir( CLEANUP => 1 );
  my $older      = copy_pair( $middle, $source_dir );
  my $bad        = copy_pair( $newest, $source_dir );
  damage( $bad );
  my $engine = HBClient::DB::Core->new( root => tempdir( CLEANUP => 1 ) );
  my $result =
      $engine->db_rebuild( backup_dir => $source_dir, expected_id => $id );
  is $result->{disposition}, 'RESTORED', 'external directory searched';
  is $result->{source},      $older,     'newest suitable snapshot selected';
  ok -f $bad && -f "$bad.json", 'external pair untouched even after mismatch';
  $engine->close;
};
subtest 'active source and malformed metadata' => sub {
  my $profile = tempdir( CLEANUP => 1 );
  my $dir     = "$profile/backups";
  mkdir $dir or die $!;
  my $candidate = copy_pair( $middle, $dir );
  my $engine    = HBClient::DB::Core->new( root => $profile );
  damage( "$candidate-wal" );
  is $engine->db_rebuild->{disposition}, 'DEFERRED',
      'uncheckpointed source skipped';
  unlink "$candidate-wal" or die $!;
  damage( "$candidate.json" );
  eval { $engine->db_restore( $candidate ) };
  like $@, qr/Invalid backup metadata/, 'bad sidecar is not a legacy backup';
  is $engine->db_rebuild->{disposition}, 'DEFERRED',
      'malformed metadata prevents fallback';
  ok -f $candidate && !-e "$profile/hbclient.db", 'nothing replaced';
};
subtest 'named checksum and early retirement' => sub {
  my $profile = tempdir( CLEANUP => 1 );
  my $file    = "$profile/plain.db";
  copy( $middle, $file ) or die $!;
  open my $sum, '>', "$file.sha256" or die $!;
  print {$sum} Digest::SHA::sha256_hex( contents( $file ) ), "\n";
  close $sum or die $!;
  my $available = 100000000;
  my $engine = HBClient::DB::Core->new(
                         root        => $profile,
                         space_probe => sub { return ( 100000000, $available ) }
  );
  is_deeply $engine->db_restore( $file ), $original,
      'standalone checksum accepted';
  my @saved = map { $engine->backup } 1 .. 3;
  damage( $saved[1] );
  $available = $engine->backup_status->{execution_bytes} - 1;
  eval { $engine->backup };
  like $@, qr/could not be verified/,
      'bad surviving digest blocks early retirement';
  ok -e $saved[0] && -e "$saved[0].json", 'oldest pair retained';
  $engine->close;
};
done_testing;
