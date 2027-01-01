use v5.40;
use common::sense;

use File::Copy qw(copy);
use File::Temp qw(tempdir);
use Test::More;

use HBClient::DB::Core;

local $ENV{HOME} = tempdir( CLEANUP => 1 );

my $root   = tempdir( CLEANUP => 1 );
my $legacy = tempdir( CLEANUP => 1 );
for my $migration ( glob 'share/migrations/000[1-7]_*.sql' ) {
  copy( $migration, $legacy ) or die $!;
}
my $old    = HBClient::DB::Core->new( root => $root, migrations => $legacy );
my $before = $old->initialize( create => 1 );
is $before->{schema_version}, 7, 'prior profile';
my $ih    = 'b' x 40;
my $table = 'torrent_occurrences';
my $record = {
  ih            => $ih,
  discovered_on => 1,
  size          => 42,
  mtime         => 1234567890,
  source        => 'local',
  md5           => 'e' x 32,

  path        => 'abc.torrent',
  volume_uuid => 'drive'};
$old->transaction(
  sub {
    $old->insert( table => $table, records => [$record] );
    $old->insert( table   => 'torrents',
                  records => [ {ih => $ih, discovered_on => 1} ] );
    return {ok => 1};
  } );
$old->{dbh}->do( 'UPDATE torrent_occurrences SET keeper=1' );
$old->close;
my $db    = HBClient::DB::Core->new( root => $root );
my $after = $db->initialize;
is $after->{schema_version}, 11,                     'upgraded';
is $after->{database_id},    $before->{database_id}, 'same database';
is_deeply $db->select(
                  table  => 'torrent_trackers',
                  fields => [qw(ih keeper_hbid status tracker_id credential_id)]
    ),
    [
      {
       ih            => $ih,
       keeper_hbid   => 1,
       status        => 'PENDING',
       tracker_id    => undef,
       credential_id => undef}
    ],
    'legacy keeper preserved without granting participation';
my $fields = [ keys %$record, qw(hbid inode ctime) ];
is_deeply $db->select( table => $table, fields => $fields ),
    [ {%$record, hbid => 1, inode => undef, ctime => undef} ],
    'old values preserved, no invented observations';
is_deeply( $db->select( table => 'volumes', fields => ['volume_uuid'] ),
           [ {volume_uuid => 'drive'} ],
           'migration retains legacy volume' );
eval { $db->{dbh}->do( 'DELETE FROM volumes' ) };
like( $@, qr/FOREIGN KEY/i, 'volume removal cannot orphan an occurrence' );
my $change = {
              inode => 5000000001,
              mtime => 1700000000123456,
              ctime => 1700000000123457};
$db->update( table => $table, where => {hbid => 1}, set => $change );
my $key = $db->insert(
        table   => $table,
        records => [ {ih => $ih, discovered_on => 2, inode => 0, ctime => -10} ]
);
is_deeply $key, [ {hbid => 2} ], 'sequence preserved';
is_deeply $db->select(
                       table  => $table,
                       fields => [qw(inode ctime)],
                       where  => {inode => 0}
    ),
    [ {inode => 0, ctime => -10} ], 'zero inode and pre-epoch time';

for my $invalid ( {inode => -1},
                  {inode => 1.5},
                  {ctime => 'unknown'},
                  {ctime => 0.5} )
{
  eval { $db->update( table => $table, where => {hbid => 1}, set => $invalid ) };
  like $@, qr/constraint|cannot store/i, 'invalid stat rejected';
}
$db->close;
is_deeply $db->initialize, $after, 'reopen';
is_deeply $db->select(
                       table  => $table,
                       fields => $fields,
                       where  => {hbid => 1}
    ),
    [ {%$record, %$change, hbid => 1} ],
    'precise values persist after failed writes';
is_deeply $db->verify, $after, 'integrity check';
$db->close;
done_testing;
