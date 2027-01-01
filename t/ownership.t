use v5.40;
use common::sense;

use File::Temp qw(tempdir);
use Test::More;
use Time::HiRes ();
use feature     qw(signatures);

use HBClient::Credentials;
use HBClient::DB::Core;
use HBClient::Errors;
use HBClient::Injector::Local;
use HBClient::Source::Local;

local $ENV{HOME} = tempdir( CLEANUP => 1 );
my $root = tempdir( CLEANUP => 1 );
my $db   = HBClient::DB::Core->new( root => $root );
$db->db_create;
my $dbh = $db->{dbh};
my $injector =
    HBClient::Injector::Local->new(
                                db     => $db,
                                errors => HBClient::Errors->new( root => $root )
    );
$db->insert(
             table   => 'volumes',
             records => [
                         {
                          volume_uuid => 'AAFFAAFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF',
                          name        => 'test',
                          discovered_on => 1,
                          last_seen     => 1}
             ] );
my $first = 'x' x 32;
my $other = 'y' x 32;
my $scan  = {files => {}};
my $add   = sub ( $host, $token, $address = undef ) {
  my $url  = $address // "https://$host/$token/announce";
  my $path = "$root/$host.torrent";
  open my $file, '>:raw', $path or die $!;
  print $file 'd8:announce', length( $url ), ":$url",
      '4:infod4:name1:x6:source3:Empee';
  close $file;
  my @stat = Time::HiRes::stat( $path );
  $scan->{files}{$path} = {
                          volume_uuid => 'AAFFAAFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF',
                          permission  => 'readonly',
                          path        => "$host.torrent",
                          device      => $stat[0],
                          inode       => $stat[1],
                          size        => $stat[7],
                          mtime       => sprintf( '%.0f', $stat[9] * 1000000 ),
                          ctime       => sprintf( '%.0f', $stat[10] * 1000000 )
  };
};
$add->( 'tracker.happyfappy.net',       $first );
$add->( 'tracker.happyfappy.org',       $first );
$add->( 'tracker.empornium.sx',         $first );
$add->( 'tracker.empornium.sx.example', $other );
$add->( 'torrents.empornium.me',        $other );
$add->( 'pornbay.org',                  $first );
$add->( 'tracker.pornbay.wtf',          $other );
my $result = $injector->compare( $scan );
is $injector->retain( $result ), 7, 'all occurrences retained';
is $dbh->selectrow_array( 'SELECT count(*) FROM torrent_trackers' ), 3,
    'one relationship per logical owner and ih';
is $dbh->selectrow_array(
"SELECT count(*) FROM torrent_trackers WHERE status='PENDING' AND keeper_hbid IS NULL"
), 3, 'no activation or keeper';
is $dbh->selectrow_array( 'SELECT count(*) FROM tracker_credentials' ), 4,
    'distinct owners and competing credentials preserved';
is $dbh->selectrow_array(
"SELECT count(*) FROM trackers WHERE default_credential_id IS NULL AND name='PornBay'"
), 1, 'no winner by scan order';
is $dbh->selectrow_array(
"SELECT count(*) FROM tracker_endpoints WHERE tracker_id IS NULL AND status='QUARANTINED'"
), 1, 'historical endpoint blocked';
is $dbh->selectrow_array(
"SELECT count(*) FROM tracker_endpoints WHERE tracker_id IS NULL AND status='UNKNOWN'"
), 1, 'lookalike deferred';
my ( $relationship, $owner ) = $dbh->selectrow_array(
"SELECT relationship_id,tracker_id FROM torrent_trackers JOIN trackers USING(tracker_id) WHERE name='HappyFappy'"
);
ok +HBClient::Credentials->effective_value( $db, $relationship ) eq $first,
    'inherited default';
my $override = HBClient::Credentials->store( $db, $owner, 'passkey', $other );
$db->update(
             table => 'torrent_trackers',
             where => {relationship_id => $relationship},
             set   => {credential_id   => $override} );
$injector->retain( $injector->compare( $scan, inspect_known => 1 ) );
ok +HBClient::Credentials->effective_value( $db, $relationship ) eq $other,
    'explicit override survives';
is $dbh->selectrow_array( 'SELECT count(*) FROM tracker_credentials' ), 5,
    'repeat inspection reuses stored credentials';
is $injector->retain( $injector->compare( $scan ) ), 0, 'unchanged pass';

# Recognition is independent of the payload and of other loopback services.
$add->( 'beload',    $first, "http://tracker.beload.org:6565/$first/announce" );
$add->( 'fixture',   undef,  'http://127.0.0.1:34000/announce' );
$add->( 'otherport', undef,  'http://127.0.0.1:34001/announce' );
$add->( 'otherpath', undef,  'http://127.0.0.1:34000/announce.php' );
$add->( 'otherprotocol', undef, 'https://127.0.0.1:34000/announce' );
$add->( 'withkey',       undef, "http://127.0.0.1:34000/$other/announce" );
$injector->retain( $injector->compare( $scan ) );
is_deeply $dbh->selectall_arrayref(
"SELECT name,development,default_credential_id IS NOT NULL FROM trackers WHERE name IN ('HBServer','BeLoad') ORDER BY name"
    ), [ [ 'BeLoad', 0, 1 ], [ 'HBServer', 1, 0 ] ],
    'only BeLoad receives a credential';
is $dbh->selectrow_array(
"SELECT count(*) FROM tracker_endpoints WHERE hostname='127.0.0.1' AND tracker_id IS NOT NULL"
), 1, 'only exact HBServer endpoint recognized';
is $dbh->selectrow_array(
"SELECT count(*) FROM torrent_trackers JOIN trackers USING(tracker_id) WHERE name IN ('HBServer','BeLoad') AND status='PENDING' AND keeper_hbid IS NULL"
), 2, 'independent pending relationships';
is $injector->retain( $injector->compare( $scan ) ), 0, 'repeat scan unchanged';
my $logs = '';

for my $file ( "$root/logs/errors.log", "$root/DEV/errors.log" ) {
  open my $fh, '<', $file or die $!;
  local $/;
  $logs .= <$fh>;
}
ok $logs =~ /tracker_source_conflict/ && $logs =~ /info\.source/,
    'diagnostic identifies conflicting field';
ok index( $logs, $first ) < 0 && index( $logs, $other ) < 0,
    'no secrets in logs';
$db->close;
done_testing;
