use v5.40;
use common::sense;
use feature qw(signatures);
use Test::More;
use File::Temp qw(tempdir);
use HBClient::Storage;
use HBClient::DB::Core;

local $ENV{HOME} = tempdir( CLEANUP => 1 );

my $root      = tempdir( CLEANUP => 1 );
my $directory = "$root/space with blanks";
mkdir $directory or die $!;
my $capacity  = 10000;
my $available = 2000;
my @targets;
my $probe = sub ( $path ) {
  push @targets, $path;
  return ( $capacity, $available );
};
my $storage = HBClient::Storage->new( space_probe => $probe );
my $status  = $storage->status( path => $directory );
is $status->{capacity_bytes}, 10000,      'volume capacity';
is $status->{reserve_bytes},  200,        'two percent by default';
is $status->{usable_bytes},   1800,       'reserve excluded';
is $targets[-1],              $directory, 'probe received exact directory';

for my $case (
               [ 2000, 'NORMAL',             1, 0,    0 ],
               [ 1700, 'NORMAL',             1, 0,    0 ],
               [ 1699, 'WARNING',            1, 0,    1 ],
               [ 1200, 'WARNING',            1, 0,    500 ],
               [ 1199, 'INSUFFICIENT_SPACE', 0, 1,    501 ],
               [ 0,    'INSUFFICIENT_SPACE', 0, 1200, 1700 ] )
{
  my ( $free, $disposition, $allowed, $shortfall, $forecast ) = @$case;
  $available = $free;
  my $result = $storage->assess(
                                 path        => $directory,
                                 required    => 1000,
                                 anticipated => 1500 );
  is_deeply [
             @$result{
               qw(disposition allowed shortfall_bytes forecast_shortfall_bytes)}
      ],
      [ $disposition, $allowed, $shortfall, $forecast ],
      "thresholds with $free bytes free";
}
is $storage->status( path => $directory )->{usable_bytes}, 0,
    'usable bytes never negative';
ok !$storage->assess( path => $directory, required => 0 )->{allowed},
    'reserve respected even at zero demand';
$capacity  = 10001;
$available = 201;
is $storage->status( path => $root )->{reserve_bytes}, 201,
    'reserve rounded up';
my $custom =
    HBClient::Storage->new( reserve_percent => 1.5, space_probe => $probe );
is $custom->status( path => $root )->{reserve_bytes}, 151, 'fractional reserve';
is $custom->assess( path => $root, required => 50 )->{disposition}, 'NORMAL',
    'forecast defaults to immediate demand';

@targets = ();
is $storage->status( path => "$directory/missing" )->{disposition}, 'UNKNOWN',
    'missing directory is inconclusive';
my $offline =
    $storage->assess( path => $directory, required => 1, volume_online => 0 );
is $offline->{disposition}, 'VOLUME_OFFLINE', 'known offline';
ok !$offline->{allowed} && !exists $offline->{available_bytes},
    'offline is not zero capacity';
chmod 0500, $directory or die $!;
SKIP: {
  skip 'account can override directory permissions', 1 if -w $directory;
  is $storage->status( path => $directory )->{disposition}, 'ACCESS_DENIED',
      'unwritable destination';
}
chmod 0700, $directory or die $!;
is scalar @targets, 0, 'never probed another filesystem';
for my $bad (
              sub { die "probe failed\n" },
              sub { return () },
              sub { return ( 0,   0 ) },
              sub { return ( 100, 101 ) },
              sub { return ( 100, -1 ) },
              sub { return ( 100, 'unknown' ) } )
{
  my $result = HBClient::Storage->new( space_probe => $bad )
      ->assess( path => $root, required => 1 );
  is $result->{disposition}, 'UNKNOWN', 'failed or inconsistent probe';
  ok !$result->{allowed} && !exists $result->{usable_bytes},
      'no invented headroom';
}
my $changed = HBClient::Storage->new(
  space_probe => sub {
    rename $directory, "$directory.old" or die $!;
    mkdir $directory or die $!;
    return ( 1000, 1000 );
  } );
is $changed->status( path => $directory )->{disposition}, 'UNKNOWN',
    'destination replaced during assessment';
my $actual = HBClient::Storage->new->status( path => $directory );
is $actual->{disposition}, 'NORMAL', 'real df probe with spaces';
cmp_ok $actual->{capacity_bytes}, '>', 0, 'real capacity is positive';
for my $invalid ( -1, 100, 'bogus' ) {
  eval { HBClient::Storage->new( reserve_percent => $invalid ) };
  like $@, qr/Invalid storage/, 'invalid reserve';
}
for my $bad ( {},
              {required => -1},
              {required => 1.2},
              {required => 50, anticipated => 49} )
{
  eval { $storage->assess( path => $root, %$bad ) };
  like $@, qr/byte count|Forecast/, 'invalid demand rejected';
}

# The backup forecast can precede creation of the managed backup directory.
# Once it exists, measure there even if it is a separate mount.
$capacity = $available = 100000000;
my $db = HBClient::DB::Core->new( root => $root, space_probe => $probe );
$db->initialize( create => 1 );
is $targets[-1], $root, 'initial forecast uses profile';
my $snapshot = $db->backup;
is $targets[-1], "$root/backups", 'execution measures backup directory';
my $backup = $db->backup_status;
is $backup->{disposition}, 'NORMAL', 'backup uses common assessment';
$available = $backup->{execution_bytes} - 1;
eval { $db->backup };
like $@, qr/free at least 1 B /, 'exact shortfall reported';
ok -s $snapshot, 'blocked operation preserves snapshot';
$available = $capacity;
$db->backup;
$db->backup;
my $before = $db->backup_status->{backups};
$available = undef;
eval { $db->backup };
like $@, qr/UNKNOWN/, 'unmeasurable capacity blocks backup with full rotation';
$available = $capacity;
is_deeply $db->backup_status->{backups}, $before,
    'unknown capacity never triggers early retirement';
$db->close;
done_testing;
