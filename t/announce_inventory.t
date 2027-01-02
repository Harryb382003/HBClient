use v5.40;
use common::sense;

use Cwd        qw(abs_path);
use File::Copy qw(copy);
use File::Temp qw(tempdir);
use Test::More;
use feature qw(signatures);

use HBClient::DB::Core;
use HBClient::Errors;
use HBClient::Injector::Batch;
use HBClient::Injector::Local;
use HBClient::Injector::Volume;
use HBClient::Source::Core;

local $ENV{HOME} = tempdir( CLEANUP => 1 );
my $root    = tempdir( CLEANUP => 1 );
my $old_dir = tempdir( CLEANUP => 1 );
for my $file ( glob 'share/migrations/00*.sql' ) {
  if ( $file =~ m{/00(?:0[1-9]|1[01])_} ) { copy( $file, $old_dir ) or die $!; }
}
my $old = HBClient::DB::Core->new( root => $root, migrations => $old_dir );
$old->db_create;
my $ih = 'a' x 40;
$old->transaction(
  sub {
    my $dbh = $old->{dbh};
    $dbh->do( 'INSERT INTO torrent_occurrences(ih,discovered_on) VALUES (?,1)',
              undef, $ih );
    $dbh->do( 'INSERT INTO torrents(ih,discovered_on) VALUES (?,1)',
              undef, $ih );
    $dbh->do( "INSERT INTO trackers(name,discovered_on) VALUES('Test',1)" );
    $dbh->do(
"INSERT INTO tracker_endpoints(tracker_id,scheme,hostname,port,path_template,discovered_on) VALUES(1,'https','old.example',443,'/announce',1)"
    );
    $dbh->do( "INSERT INTO torrent_announces VALUES (1,1,'announce',0,0)" );
    $dbh->do(
"INSERT INTO torrent_trackers(ih,tracker_id,keeper_hbid,discovered_on) VALUES (?,1,1,1)",
      undef, $ih );
    return {ok => 1};
  } );
$old->close;
my $db = HBClient::DB::Core->new( root => $root );
is $db->initialize->{schema_version}, 16, 'upgrade populated v11';
my $dbh = $db->{dbh};
is_deeply $dbh->selectall_arrayref(
'SELECT relationship_id,tracker_id,endpoint_id,status,tier,position,discovered_on FROM torrent_tracker_endpoints'
    ), [ [ 1, 1, 1, 'PENDING', undef, undef, 1 ] ],
    'backfill preserves ownership without inventing preferences';
is_deeply $dbh->selectall_arrayref(
'SELECT keeper_hbid,endpoint_id,hostname FROM torrent_trackers JOIN torrent_announces ON keeper_hbid=hbid JOIN tracker_endpoints USING(endpoint_id)'
), [ [ 1, 1, 'old.example' ] ], 'keeper evidence preserved';
eval { $dbh->do( 'DELETE FROM torrent_announces' ) };
like $@, qr/lacks tracker evidence/, 'keeper protection restored';
my $dir  = abs_path( tempdir( CLEANUP => 1 ) );
my $uuid = 'AAFFAAFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF';
my $source = HBClient::Source::Core->new(
  unknown_volume => 'include',
  volume_probe   => sub {
    if ( $_[0] eq 'mount' ) { return ( 'disk', $dir ); }
    return $uuid;
  },
  volume_snapshot => sub {
    return [
             {
              name        => 'Test',
              volume_uuid => $uuid,
              mount_point => $dir,
              writable    => 1} ];
  } );
my $injector =
    HBClient::Injector::Local->new(
                                db     => $db,
                                errors => HBClient::Errors->new( root => $root )
    );
my $scan = sub {
  my $inventory = HBClient::Injector::Volume->discover( $db, $source, [$dir] );
  for my $path ( keys %{$inventory->{files}} ) {
    $inventory->{files}{$path}{permission} =
        $path =~ m{/ro} ? 'readonly' : 'include';
  }
  return $injector->compare( $inventory, cleanup => {deduplicate => 1} );
};

sub save( $name, $bytes ) {
  open my $out, '>:raw', "$dir/$name.torrent" or die $!;
  print $out $bytes;
  close $out;
}
my $passkey = 'Z' x 32;
my $url     = "https://new.example/$passkey/announce";
my $udp     = 'udp://missing.example/announce';
my $wss     = 'wss://web.example/';
my $info    = '4:infod4:name1:xee';
my $primary = length( $url ) . ":$url";
my $full =
      "d8:announce"
    . $primary
    . '13:announce-listll'
    . $primary
    . length( $udp ) . ":$udp" . 'el'
    . length( $wss ) . ":$wss" . 'ee'
    . $info;
for my $file ( qw(b c ro1 ro2) ) { save( $file, $full ); }
save( 'variant', 'd' . $info );
my $initial = $scan->();
is $injector->retain( $initial ), 4,
    'one representative per MD5 and both protected copies';
is $initial->{counts}{endpoints_inserted}, 3, 'once per endpoint';
is $dbh->selectrow_array(
                   'SELECT count(*) FROM torrent_announces WHERE hbid<>1' ), 12,
    'four positions per retained copy';
is $dbh->selectrow_array(
               'SELECT count(*) FROM tracker_endpoints WHERE port IS NULL' ), 1,
    'preserve missing port';
is $dbh->selectrow_array(
               "SELECT count(*) FROM tracker_endpoints WHERE scheme='wss'" ), 1,
    'WSS stored';
is $dbh->selectrow_array( 'SELECT count(*) FROM tracker_credentials' ), 0,
    'no automatic credential assignment';
is $dbh->selectrow_array(
          'SELECT count(*) FROM tracker_endpoints WHERE instr(path_template,?)',
          undef, $passkey ),
    0, 'only templates';

for my $sql (
"UPDATE tracker_endpoints SET tracker_id=1,status='ACTIVE' WHERE port IS NULL",
  "UPDATE tracker_endpoints SET port=NULL WHERE scheme='https'",
"INSERT INTO tracker_endpoints(scheme,hostname,path_template,discovered_on) VALUES('udp','MISSING.EXAMPLE','/announce',1)"
    )
{
  eval { $dbh->do( $sql ) };
  like $@, qr/constraint/i, 'reject invalid or duplicate unknown port';
}
my ( $id ) = $dbh->selectrow_array(
                "SELECT hbid FROM torrent_occurrences WHERE path='b.torrent'" );
ok $id, 'stable writable representative';
is $dbh->selectrow_array( "SELECT count(*) FROM torrent_domains" ), 12,
    'four domain contexts per retained announce copy';
is $dbh->selectrow_array(
    "SELECT count(*) FROM torrent_occurrences WHERE domain_inspected_on IS NULL"
), 1, 'legacy occurrence unknown, empty inspected occurrence known';
$dbh->do( "UPDATE domains SET last_seen=NULL WHERE hostname='new.example'" );
save( 'a', $full );
my $warm = $scan->();
is $injector->retain( $warm ), 0,
    'new earlier duplicate does not displace representative';
save( 'ro3', $full );
my $copy = $scan->();
is $copy->{counts}{decoded},   0, 'reuse inspected metadata';
is $injector->retain( $copy ), 1, 'new protected copy';
is $dbh->selectrow_array(
"SELECT count(*) FROM torrent_announces JOIN torrent_occurrences USING(hbid) WHERE path='ro3.torrent'"
), 4, 'copied ordered positions';
$dbh->do(
       'UPDATE torrent_occurrences SET announce_inspected_on=NULL WHERE hbid=?',
       undef, $id );
is $injector->retain( $scan->() ), 1, 'backfill omitted inspection';
is $dbh->selectrow_array(
"SELECT count(*) FROM torrent_domains JOIN torrent_occurrences USING(hbid) WHERE path='ro3.torrent'"
), 4, 'cached domains inherited';
is $dbh->selectrow_array(
          "SELECT last_seen FROM domains WHERE hostname='new.example'" ), undef,
    'cache reuse does not refresh domain clock';
save( 'b', 'd8:announce' . length( $wss ) . ":$wss" . $info );
my $refresh = $scan->();
is $injector->retain( $refresh ), 2,
    'changed variant and replacement representative for old digest';
is_deeply $dbh->selectall_arrayref(
'SELECT field,scheme FROM torrent_announces JOIN tracker_endpoints USING(endpoint_id) WHERE hbid=?',
  undef,
  $id
    ),
    [ [ 'announce', 'wss' ] ], 'replaced stale positions';
save( 'b', 'd7:comment1:y' . $info );
$dbh->do(
"CREATE TEMP TRIGGER fail_link BEFORE DELETE ON torrent_announces BEGIN SELECT RAISE(ABORT,'forced failure'); END"
);
eval { $injector->retain( $scan->() ) };
like $@, qr/forced failure/, 'failed child aborts parent';
$dbh->do( 'DROP TRIGGER fail_link' );
is $injector->retain( $scan->() ), 1, 'retry after rollback';
is $dbh->selectrow_array( 'SELECT count(*) FROM torrent_announces WHERE hbid=?',
                          undef, $id ),
    0, 'trackerless refresh removes stale positions';
is $injector->retain( $scan->() ), 0, 'no repeat writes';
is(
    HBClient::Injector::Batch->new->required_operations(
                                               {
                                                occurrences => [ {} ],
                                                announces   => [ {}, {} ],
                                                tracker_relationships => [ {} ]}
    ),
    4,
    'child rows count towards limit' );

my $comment =
'https://Site.example./one https://site.example/two http://127.0.0.1/ https://user:secret@private.example/';
my $cover = 'https://img.example/cover';
my $description =
    '[img]https://img.example/1[/img][img]https://img.example/2[/img]';
my $meta =
      'd7:comment'
    . length( $comment )
    . ":$comment"
    . '4:infod4:name1:xe8:metadatad9:cover url'
    . length( $cover )
    . ":$cover"
    . '11:description'
    . length( $description )
    . ":$description" . 'ee';
save( 'b', $meta );
is $injector->retain( $scan->() ), 1, 'metadata acquisition';
my $query =
'SELECT hostname,context,reference_count FROM torrent_domains JOIN domains USING(domain_id) WHERE hbid=? ORDER BY context';
is_deeply $dbh->selectall_arrayref( $query, undef, $id ),
    [
      [ 'site.example', 'COMMENT',     2 ],
      [ 'img.example',  'COVER_URL',   1 ],
      [ 'img.example',  'DESCRIPTION', 2 ]
    ],
    'context counts, no IP or userinfo';
my ( $domain ) = $dbh->selectrow_array(
                "SELECT domain_id FROM domains WHERE hostname='site.example'" );

for my $sql (
         "INSERT INTO torrent_domains VALUES ($id,$domain,'COMMENT',1)",
         "INSERT INTO torrent_domains VALUES ($id,$domain,'INVALID',1)",
         "INSERT INTO torrent_domains VALUES ($id,$domain,'DESCRIPTION',0)",
         "INSERT INTO torrent_domains VALUES ($id,99999,'COMMENT',1)",
         "INSERT INTO torrent_domains VALUES (99999,$domain,'COMMENT',1)",
         "UPDATE torrent_occurrences SET domain_inspected_on=-1 WHERE hbid=$id",
         "DELETE FROM domains WHERE domain_id=$domain" )
{
  eval { $dbh->do( $sql ) };
  like $@, qr/constraint/i, 'reject invalid domain state';
}
$dbh->do(
     "UPDATE torrent_occurrences SET domain_inspected_on=NULL WHERE hbid=$id" );
$dbh->do( "UPDATE domains SET last_seen=NULL WHERE domain_id=$domain" );
is $injector->retain( $scan->() ), 1,
    'backfill domain inspection independently';
ok $dbh->selectrow_array(
                      "SELECT last_seen FROM domains WHERE domain_id=$domain" ),
    'fresh acquisition updates last_seen';
is $injector->retain( $scan->() ), 0, 'backfill once';
my $one = 'https://site.example/only';
save( 'b', 'd7:comment' . length( $one ) . ":$one" . $info );
$dbh->do(
"CREATE TEMP TRIGGER fail_domain BEFORE DELETE ON torrent_domains BEGIN SELECT RAISE(ABORT,'forced failure'); END"
);
eval { $injector->retain( $scan->() ) };
like $@, qr/forced failure/, 'domain failure rolls back inspection';
$dbh->do( 'DROP TRIGGER fail_domain' );
is $injector->retain( $scan->() ), 1, 'retry unchanged input after rollback';
is_deeply $dbh->selectall_arrayref( $query, undef, $id ),
    [ [ 'site.example', 'COMMENT', 1 ] ], 'update count and prune old contexts';
save( 'b', 'invalid' );
is $injector->retain( $scan->() ), 0, 'failed decode skipped';
is_deeply $dbh->selectall_arrayref( $query, undef, $id ),
    [ [ 'site.example', 'COMMENT', 1 ] ], 'failed decode preserves references';
$dbh->do( "DELETE FROM torrent_occurrences WHERE hbid=$id" );
is_deeply $dbh->selectall_arrayref( $query, undef, $id ), [],
    'occurrence deletion cascades';
$db->verify;
$db->close;
done_testing;
