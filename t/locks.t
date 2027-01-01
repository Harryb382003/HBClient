use v5.40;
use common::sense;

use File::Copy qw(copy);
use File::Temp qw(tempdir);
use IPC::Open2;
use Test::More;
use feature qw(signatures);

use HBClient::DB::Core;
use HBClient::Torrent::Identity ();

local $ENV{HOME} = tempdir( CLEANUP => 1 );
my $root = tempdir( CLEANUP => 1 );
my $db   = HBClient::DB::Core->new( root => $root );
eval { $db->initialize( read_only => 1 ) };
like $@, qr/Database missing/, 'reader cannot initialize a missing database';
ok !-e "$root/hbclient.lock", 'reader did not create writer lock';
my $initial = $db->initialize( create => 1 );
$db->close;

# Pause a real second process during startup, then let it finish opening
# and hold the profile until forced termination. Pipes avoid timing races.
my $program = q{
 use v5.40;
 use common::sense;
 use HBClient::DB::Core;
use HBClient::Torrent::Identity ();
 $|=1;
 my $owner=HBClient::DB::Core->new(root=>$ARGV[0],space_probe=>sub {
 say "initializing";
 scalar <STDIN>;
 return (100000000,100000000);
 });
 $owner->initialize;
 say "ready";
 scalar <STDIN>;
 $owner->close;
};
my $pid = open2( my $output, my $input, $^X, '-Ilib', '-e', $program, $root );
is scalar <$output>, "initializing\n", 'child holds initialization lock';
for my $read_only ( 0, 1 ) {
  eval { $db->initialize( read_only => $read_only ) };
  like $@, qr/initialization lock/, 'startup excludes competing opener';
}
print $input "continue\n";
is scalar <$output>, "ready\n", 'child completed startup';
eval { $db->initialize };
like $@, qr/application lock/, 'second process cannot take writer ownership';
is_deeply $db->initialize( read_only => 1 ), $initial,
    'reader alongside writer';
my $reader = HBClient::DB::Core->new( root => $root );
is_deeply $reader->initialize( read_only => 1 ), $initial, 'multiple readers';
is_deeply $reader->verify, $initial, 'independent verification';
is $reader->{dbh}->selectrow_array( 'PRAGMA query_only' ), 1,
    'SQLite query-only guard';
eval { $reader->{dbh}->do( 'DELETE FROM database_info' ) };
like $@, qr/readonly/, 'driver refuses direct write';
my $called = 0;
eval {
  $reader->transaction( sub { ++$called; return {ok => 1} } );
};
like $@, qr/read-only/, 'transaction refused';
eval {
  $reader->verified_batch(
                           {},
                           validate => \&HBClient::Torrent::Identity::validate,
                           write    => sub { ++$called },
                           read     => sub { ++$called } );
};
like $@, qr/read-only/, 'verified write refused';
is $called, 0, 'no write callbacks ran';
eval { $reader->backup };
like $@, qr/read-only/, 'reader cannot rotate backups';
ok !-d "$root/backups", 'no snapshots created';
my $other = HBClient::DB::Core->new( root => tempdir( CLEANUP => 1 ) );
ok $other->initialize( create => 1 ), 'independent profile may open';
$other->close;
kill 'KILL', $pid;
waitpid( $pid, 0 );
is $? & 127, 9, 'owner killed without closing';
$db->close;
is_deeply $db->initialize, $initial,
    'OS releases ownership despite surviving lock file and reader';
my $second = HBClient::DB::Core->new( root => $root );
eval { $second->initialize };
like $@, qr/application lock/, 'same process second object refused';
$db->close;
is_deeply $second->initialize, $initial, 'normal close releases lock';
$second->close;
$reader->close;

for my $options ( {create => 1}, {restore => 'unused'} ) {
  eval { $reader->initialize( read_only => 1, %$options ) };
  like $@, qr/read-only/, 'read-only prohibits creation or restore';
}
my $migrations = tempdir( CLEANUP => 1 );
copy( 'share/migrations/0001_database.sql',           $migrations ) or die $!;
copy( 'share/migrations/0002_backup_state.sql',       $migrations ) or die $!;
copy( 'share/migrations/0003_backup_retry.sql',       $migrations ) or die $!;
copy( 'share/migrations/0004_backup_events.sql',      $migrations ) or die $!;
copy( 'share/migrations/0005_backup_retention.sql',   $migrations ) or die $!;
copy( "share/migrations/0006_torrents.sql",           $migrations ) or die $!;
copy( 'share/migrations/0007_occurrence_source.sql',  $migrations ) or die $!;
copy( 'share/migrations/0008_occurrence_stat.sql',    $migrations ) or die $!;
copy( 'share/migrations/0012_announce_inventory.sql', $migrations ) or die $!;
copy( 'share/migrations/0011_plaintext_credentials.sql', $migrations )
    or die $!;
copy( 'share/migrations/0010_trackers.sql', $migrations ) or die $!;
copy( 'share/migrations/0009_volumes.sql',  $migrations ) or die $!;
open my $migration, '>', "$migrations/0013_added.sql" or die $!;
print $migration 'CREATE TABLE added(id INTEGER);';
close $migration;
my $upgrade =
    HBClient::DB::Core->new( root => $root, migrations => $migrations );
eval { $upgrade->initialize( read_only => 1 ) };
like $@, qr/requires migration/, 'no implicit reader migrations';
ok !-d "$root/backups", 'no pre-migration backup from reader';
is $upgrade->initialize->{schema_version}, 13,
    'failed reader releases lock for upgrade';
$upgrade->close;
my $unsafe = tempdir( CLEANUP => 1 );
symlink "$root/hbclient.lock", "$unsafe/hbclient.lock" or die $!;
eval { HBClient::DB::Core->new( root => $unsafe )->initialize( create => 1 ) };
like $@, qr/Cannot open application lock/, 'refuse symlink lock';
done_testing;
