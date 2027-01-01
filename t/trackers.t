use v5.40;
use common::sense;

use File::Temp qw(tempdir);
use Test::More;
use feature qw(signatures);

use HBClient::Credentials;
use HBClient::DB::Core;

local $ENV{HOME} = tempdir( CLEANUP => 1 );
my $db = HBClient::DB::Core->new( root => tempdir( CLEANUP => 1 ) );
$db->initialize( create => 1 );
my $dbh = $db->{dbh};
my ( $ih, $other ) = ( 'a' x 40, 'b' x 40 );

sub add( $table, @rows ) {
  return $db->insert( table => $table, records => \@rows );
}

sub reject( $description, $sql, @values ) {
  eval { $dbh->do( $sql, undef, @values ) };
  like $@, qr/constraint|keeper lacks/i, $description;
}
$db->transaction(
  sub {
    add( 'torrent_occurrences',
         map { {ih => $_, discovered_on => 1} } ( $ih, $other, $ih ) );
    add( 'torrents', map { {ih => $_, discovered_on => 1} } ( $ih, $other ) );
    return {ok => 1};
  } );
add( 'trackers', map { {name => $_, discovered_on => 1} } qw(First Second) );
add(
  'tracker_credentials',
  map {
    {
     tracker_id      => $_ == 3 ? 2 : 1,
     credential_type => 'passkey',
     secret_ref      => "vault-$_",
     discovered_on   => 1}
  } 1 .. 3 );
my %endpoint = (
                 scheme        => 'https',
                 port          => 443,
                 path_template => '/{passkey}/announce',
                 discovered_on => 1 );
add(
  'tracker_endpoints',
  map {
    { %endpoint, hostname => "tracker$_.example" }
  } 1 .. 3 );
for my $id ( 1, 2 ) {
  $db->update(
               table => 'tracker_endpoints',
               where => {endpoint_id => $id},
               set   => {tracker_id  => $id, status => 'ACTIVE'} );
}
is_deeply $db->select(
                       table  => 'tracker_endpoints',
                       fields => [qw(tracker_id status)],
                       where  => {endpoint_id => 3}
    ),
    [ {tracker_id => undef, status => 'UNKNOWN'} ], 'unknown owner is deferred';
my %primary =
    ( endpoint_id => 1, field => 'announce', tier => 0, position => 0 );
add(
  'torrent_announces',
  (
    map {
      { %primary, hbid => $_ }
    } 1 .. 3
  ),
  (
    map {
      {
       hbid        => 1,
       endpoint_id => $_,
       field       => 'announce-list',
       tier        => 1,
       position    => $_}
    } 1,
    2
  ) );
my %link =
    ( ih => $ih, keeper_hbid => 1, discovered_on => 1, status => 'ACTIVE' );
my $keys = add(
                'torrent_trackers',
                {%link, tracker_id => 1},
                {%link, tracker_id => 2},
                {%link, tracker_id => 1, ih => $other, keeper_hbid => 2} );
is scalar @$keys, 3,
    'one keeper serves two trackers and one tracker serves two identities';

sub effective( $id ) {
  return HBClient::Credentials->effective_reference( $db, $id );
}
is effective( 1 ), undef, 'no credential inferred';
$db->update(
             table => 'trackers',
             where => {tracker_id            => 1},
             set   => {default_credential_id => 1} );
is effective( 1 ), 'vault-1', 'default inherited';
is effective( 2 ), undef,     'other tracker independent';
$db->update(
             table => 'torrent_trackers',
             where => {relationship_id => 3},
             set   => {credential_id   => 1} );
$db->update(
             table => 'trackers',
             where => {tracker_id            => 1},
             set   => {default_credential_id => 2} );
is effective( 1 ), 'vault-2', 'new default applies';
is effective( 3 ), 'vault-1', 'explicit override survives rotation';
$db->update(
             table => 'torrent_trackers',
             where => {relationship_id => 3},
             set   => {credential_id   => undef} );
is effective( 3 ), 'vault-2', 'clearing override restores inheritance';
reject( 'foreign default',
        'UPDATE trackers SET default_credential_id=3 WHERE tracker_id=1' );
reject( 'foreign override',
        'UPDATE torrent_trackers SET credential_id=3 WHERE relationship_id=1' );
reject( 'in-use credential',
        'DELETE FROM tracker_credentials WHERE credential_id=2' );
reject( 'unassigned active endpoint',
        "UPDATE tracker_endpoints SET status='ACTIVE' WHERE endpoint_id=3" );
reject(
  'duplicate endpoint',
  "UPDATE tracker_endpoints SET hostname='TRACKER1.example' WHERE endpoint_id=3"
);
reject( 'bad port',     'UPDATE tracker_endpoints SET port=65536' );
reject( 'bad protocol', "UPDATE tracker_endpoints SET scheme='ftp'" );
reject( 'blank credential reference',
        "UPDATE tracker_credentials SET secret_ref=' '" );
reject( 'duplicate membership',
     'INSERT INTO torrent_trackers(ih,tracker_id,discovered_on) VALUES (?,1,1)',
     $ih );
reject( 'unrelated keeper',
        'UPDATE torrent_trackers SET keeper_hbid=2 WHERE relationship_id=1' );
reject( 'missing evidence',
        'UPDATE torrent_trackers SET keeper_hbid=3 WHERE relationship_id=2' );
reject(
  'wrong tracker on insert',
'INSERT INTO torrent_trackers(ih,tracker_id,keeper_hbid,discovered_on) VALUES (?,2,2,1)',
  $other );
reject( 'active without keeper',
       'UPDATE torrent_trackers SET keeper_hbid=NULL WHERE relationship_id=1' );
reject( 'invalid standalone tier',
        "UPDATE torrent_announces SET tier=1 WHERE field='announce'" );
reject( 'invalid list position',
        "UPDATE torrent_announces SET position=0 WHERE field='announce-list'" );
reject( 'last evidence removed',
        'DELETE FROM torrent_announces WHERE endpoint_id=2' );
reject( 'last evidence changed',
        'UPDATE torrent_announces SET endpoint_id=1 WHERE endpoint_id=2' );
reject( 'ownership changed',
        'UPDATE tracker_endpoints SET tracker_id=1 WHERE endpoint_id=2' );
$db->update(
             table => 'torrent_trackers',
             where => {relationship_id => 1},
             set   => {keeper_hbid     => 3, status => 'UNREGISTERED'} );
is_deeply $db->select(
                       table  => 'torrent_trackers',
                       fields => [qw(status keeper_hbid)],
                       where  => {relationship_id => 2}
    ),
    [ {status => 'ACTIVE', keeper_hbid => 1} ],
    'replacement and unregistration scoped to one tracker';
is_deeply $dbh->selectall_arrayref( 'PRAGMA foreign_key_check' ), [],
    'no orphans';
$db->close;
$db->initialize;
is effective( 1 ), 'vault-2', 'selection persists';
$db->close;
done_testing;
