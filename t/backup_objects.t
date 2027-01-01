use v5.40;
use common::sense;

use File::Copy   qw(copy);
use File::Temp   qw(tempdir);
use Scalar::Util qw(weaken);
use Test::More;

use HBClient::Backup::Inventory;
use HBClient::Backup::Snapshot;
use HBClient::DB::Core;

local $ENV{HOME} = tempdir( CLEANUP => 1 );

my $root      = tempdir( CLEANUP => 1 );
my $inventory = HBClient::Backup::Inventory->new( root => $root );
is $inventory->count, 0, 'fresh profile has no snapshots';
ok !defined $inventory->newest_verified, 'empty inventory';
my $db       = HBClient::DB::Core->new( root => $root );
my $identity = $db->db_create;
my $bound    = $db->backup_inventory;
my $first = $db->backup( as_object => 1, clock => sub { return 1700000000 } );
isa_ok $first, 'HBClient::Backup::Snapshot';
is $first->database_id,    $identity->{database_id},    'source identity';
is $first->schema_version, $identity->{schema_version}, 'schema';
is $first->created,        1700000000,                  'manifest time';
is $first->size,           -s $first->path,             'size';
like $first->checksum, qr/\A[0-9a-f]{64}\z/, 'digest';
is $first->id, $db->backup_state->{last_backup_id}, 'published snapshot ID';
my $second = $db->backup( clock => sub { return 1700000001 } );
ok !ref $second && -f $second, 'default remains a path';
is $inventory->oldest->id,   $first->id, 'oldest by filename';
is $inventory->newest->path, $second,    'latest by filename';
my $weak = $db;
weaken( $weak );
$db->close;
undef $db;
ok !defined $weak, 'objects do not retain live database';
ok $first->verify, 'verification after writer destruction';
my $handle = $first->open_verified;
eval { $handle->do( 'CREATE TABLE denied(id INTEGER)' ) };
like $@, qr/read.?only/i, 'reader cannot write';
$handle->disconnect;
is $bound->count, 2, 'bound inventory survives writer';
my $standalone =
    HBClient::Backup::Snapshot->new( root => $root, path => $second );
ok $standalone->verify, 'independent manifest reader';
my $other       = tempdir( CLEANUP => 1 );
my $destination = HBClient::DB::Core->new( root => $other );
is $destination->db_restore( $first )->{database_id}, $identity->{database_id},
    'restore object into independent destination';
$destination->close;
my $third = HBClient::DB::Core->new( root => tempdir( CLEANUP => 1 ) );
$third->db_create;
my $foreign = $third->backup;
$third->close;
my $extra = "$root/backups/hbclient-20000101-000000-000001.db";

for my $suffix ( '', '.json' ) {
  copy( "$foreign$suffix", "$extra$suffix" ) or die $!;
}
eval { $inventory->newest_verified };
like $@, qr/Multiple database identities/,
    'ambiguous inventory refuses automatic selection';
is $bound->count, 2, 'bound inventory excludes foreign database';
my $orphan = "$root/backups/hbclient-20000101-000000-000002.db";
copy( "$second.json", "$orphan.json" ) or die $!;
is_deeply $bound->scan->{incomplete}, [$orphan], 'orphan visible';
open my $file, '>>', $second or die $!;
print {$file} 'corruption';
close $file;
eval { $standalone->verify };
like $@, qr/SHA-256 mismatch/, 'changed snapshot rejected';
is $bound->newest_verified->id, $first->id,
    'fallback to newest verified snapshot';
ok -e $second && -e "$second.json", 'selection does not purge';
copy( "$second.json", $first->path . '.json' ) or die $!;
eval { $first->verify };
like $@, qr/manifest changed/, 'replaced manifest rejected';
my $empty = HBClient::DB::Core->new( root => tempdir( CLEANUP => 1 ) );
eval { $empty->db_restore( $first ) };
like $@, qr/manifest changed/, 'restore pins original manifest';
done_testing;
