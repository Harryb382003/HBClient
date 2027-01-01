use v5.40;
use common::sense;
use feature qw(signatures);
use Test::More;
use File::Temp qw(tempdir);
use File::Copy qw(copy);
use HBClient::DB::Core;

local $ENV{HOME} = tempdir( CLEANUP => 1 );

# Use real SQLite snapshots with deterministic free space, never fill a disk.
my $root      = tempdir( CLEANUP => 1 );
my $available = 100000000;
my $db = HBClient::DB::Core->new(
                         early_rotation => 0,
                         root           => $root,
                         space_probe => sub { return ( 100000000, $available ) }
);
$db->initialize( create => 1 );
my $bytes   = $db->backup_status->{current_bytes};
my $reserve = 2000000;
my @paths;

for my $count ( 0 .. 3 ) {
  my $status = $db->backup_status;
  is $status->{count}, $count, "$count existing";
  my $warning   = $reserve + ( 4.5 - $count ) * $bytes;
  my $execution = $reserve + $bytes;
  is $status->{warning_bytes},   $warning,   "warning threshold at $count";
  is $status->{execution_bytes}, $execution, "execution threshold at $count";
  $available = $warning;
  is $db->backup_status->{level}, 'normal', 'exact warning threshold';
  $available = $warning - 1;
  is $db->backup_status->{level}, 'warning', 'advance warning';
  $available = $execution - 1;
  eval { $db->backup };
  like $@, qr/Not enough space.*free at least/,
      'preflight blocks with guidance';
  is_deeply $db->backup_status->{backups}, [@paths],
      'blocked attempt preserves all snapshots';
  $available = $execution;
  is $db->backup_status->{level}, 'warning',
      'exact execution threshold permitted';
  my $warnings = '';
  local $SIG{__WARN__} = sub { $warnings .= shift };
  my $path = $db->backup;
  like $path,     qr/hbclient-\d{8}-\d{6}-\d{6}\.db$/,        'dated snapshot';
  like $warnings, qr/Low space for the full backup rotation/, 'visible warning';
  push @paths, $path;
}
ok !-e shift( @paths ), 'oldest retired';
is_deeply $db->backup_status->{backups}, [@paths], 'three newest retained';
$available = 100000000;
{
  no warnings 'redefine';
  local *HBClient::DB::Core::_validate =
      sub { die "injected verification failure\n" };
  eval { $db->backup };
  like $@, qr/injected verification/, 'failed verification';
}
is_deeply $db->backup_status->{backups}, [@paths],
    'no pruning after verification failure';
$available = undef;
eval { $db->backup };
like $@, qr/Cannot determine/, 'failed capacity probe blocks backup';
$available = 100000000;
my $foreign = tempdir( CLEANUP => 1 );
my $other   = HBClient::DB::Core->new( root => $foreign );
$other->initialize( create => 1 );
my $foreign_path = "$root/backups/hbclient-20000101-000000-000001.db";
copy( $other->backup, $foreign_path ) or die $!;
my $latest = $db->backup;
ok -f $foreign_path, 'unrelated profile preserved';
is $db->backup_status->{count}, 3, 'foreign snapshot excluded';
$db->close;
my $warnings = '';
local $SIG{__WARN__} = sub { $warnings .= shift };
$available = 0;
$db->initialize;
like $warnings, qr/Not enough space for the next backup/,
    'startup warns before next backup';
$db->close;
my $backup_probes = 0;
my $profile       = tempdir( CLEANUP => 1 );
my $custom = HBClient::DB::Core->new(
  root             => $profile,
  backup_qty       => 1,
  space_multiplier => 2,
  reserve_percent  => 5,
  space_probe      => sub ( $path ) {

    # Only the second measurement in the backup directory simulates low space.
    if ( $path eq "$profile/backups" && ++$backup_probes > 1 ) {
      return ( 100000000, 0 );
    }
    return ( 100000000, 100000000 );
  } );
$custom->initialize( create => 1 );
$warnings = '';
$custom->backup;
like $warnings, qr/Not enough space/, 'post-backup warning';
is $custom->backup_status->{warning_bytes}, 5000000 + 2 * $bytes,
    'configuration honored';
eval { HBClient::DB::Core->new( root => $root, backup_qty => 0 ) };
like $@, qr/Invalid backup settings/, 'zero retention rejected';

# Simulate a large import without changing the migration fixtures.
my $growth = HBClient::DB::Core->new(
                          root        => $root,
                          space_probe => sub { return ( 100000000, 100000000 ) }
);
$growth->initialize;
$growth->transaction(
  sub {
    $growth->{dbh}
        ->do( 'CREATE TABLE growth AS SELECT zeroblob(262144) AS data' );
    return {ok => 1};
  } );
my $forecast = $growth->backup_status;
cmp_ok $forecast->{current_bytes}, '>', $forecast->{average_bytes},
    'larger live database';
is $forecast->{execution_bytes}, $reserve + $forecast->{current_bytes},
    'execution covers growth';
is $forecast->{warning_bytes}, $reserve + 1.5 * $forecast->{current_bytes},
    'growth raises warning';
$growth->close;
done_testing;
