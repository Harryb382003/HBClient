use v5.40;
use common::sense;

use File::Temp qw(tempdir);
use Test::More;
use Time::HiRes ();
use feature     qw(signatures);

use HBClient::DB::Core;
use HBClient::Errors;
use HBClient::Injector::Local;
use HBClient::Keeper::Selection;
use HBClient::Torrent::Domains;

local $ENV{HOME} = tempdir( CLEANUP => 1 );
my $root = tempdir( CLEANUP => 1 );
my $db   = HBClient::DB::Core->new( root => $root );
$db->db_create;
my $injector =
    HBClient::Injector::Local->new(
                                db     => $db,
                                errors => HBClient::Errors->new( root => $root )
    );
my $scan     = {files => {}, volume_plan => {registry => {}}};
my $registry = $scan->{volume_plan}{registry};
my $url      = 'http://127.0.0.1:34000/announce';
my $info     = '4:infod4:name1:xee';
my $bytes    = 'd8:announce' . length( $url ) . ":$url";
my $add      = sub ( $uuid, $data ) {
  $db->insert(
               table   => 'volumes',
               records => [
                            {
                             volume_uuid   => $uuid,
                             name          => $uuid,
                             discovered_on => 1,
                             last_seen     => 1}
               ] );
  my $path = "$root/$uuid.torrent";
  open my $fh, '>:raw', $path or die $!;
  print $fh $data;
  close $fh;
  my @stat = Time::HiRes::lstat( $path );
  $registry->{$uuid} = {permission => 'readonly', availability => 'MOUNTED'};
  $scan->{files}{$path} = {
                           volume_uuid => $uuid,
                           permission  => 'readonly',
                           path        => "$uuid.torrent",
                           device      => $stat[0],
                           inode       => $stat[1],
                           size        => $stat[7],
                           mtime       => sprintf( '%.0f', $stat[9] * 1000000 ),
                           ctime       => sprintf( '%.0f', $stat[10] * 1000000 )
  };
};
my $result;
my $refresh = sub {
  $result = $injector->compare( $scan, inspect_known => 1 );
  $injector->retain( $result );
};
my $plan = sub( $managed = {} ) {
  my $report =
      HBClient::Keeper::Selection->plan( $db, $scan, $result, $managed );
  return $report->{plans}{1};
};
$add->( 'A', $bytes . $info );
$refresh->();
is $plan->()->{pass},          'A', 'uncontested';
is $plan->()->{proposed_hbid}, 1,   'readonly can stand alone';
$add->( 'B', $bytes . $info );
$add->( 'C', $bytes . $info );
$refresh->();
is $plan->()->{pass},          'B', 'identical copies';
is $plan->()->{proposed_hbid}, 1,   'lowest id breaks tie';

for my $uuid ( qw(B C) ) {
  $registry->{$uuid}{permission} =
      $scan->{files}{"$root/$uuid.torrent"}{permission} = 'include';
  $registry->{$uuid}{internal} = $uuid eq 'C' ? 1 : 0;
  is $plan->()->{proposed_hbid}, $uuid eq 'B' ? 2 : 3, "prefer volume $uuid";
}
is $plan->( {2 => 1} )->{proposed_hbid}, 2, 'managed before fixed';
is $db->{dbh}
    ->selectrow_array( 'SELECT count(keeper_hbid) FROM torrent_trackers' ), 0,
    'proposals never stored';
$db->update(
             table => 'torrent_trackers',
             where => {relationship_id => 1},
             set   => {keeper_hbid     => 1} );
is $plan->( {2 => 1} )->{proposed_hbid}, 1, 'preserve existing keeper';
$registry->{A}{availability} = 'OFFLINE';
is $plan->()->{pass}, 'deferred', 'offline keeper protected';
$registry->{A}{availability} = 'MOUNTED';
my $other = 'http://tracker.beload.org:6565/' . ( 'x' x 32 ) . '/announce';
$add->(
        'MIX',
        $bytes
            . '13:announce-listll'
            . length( $other ) . ":"
            . $other . 'ee'
            . $info );
$refresh->();
my $mixed = HBClient::Keeper::Selection->plan( $db, $scan, $result );
is $mixed->{counts}{combined}, 1, 'combined occurrence recognized';
is $mixed->{plans}{1}{pass}, 'B',
    'combined evidence does not compete with independent copies';
is $mixed->{plans}{2}{pass}, 'deferred',
    'combined evidence alone cannot serve second tracker';
$add->( 'D', $bytes . '7:comment1:y' . $info );
$refresh->();
is $plan->()->{pass}, 'C1', 'additional comment completes the representation';
my $winner = $plan->()->{proposed_hbid};
is $db->{dbh}
    ->selectrow_array( 'SELECT path FROM torrent_occurrences WHERE hbid=?',
                       undef, $winner ),
    'D.torrent', 'complete copy outranks incomplete existing keeper';
my $saved = $result->{decoded};
$result->{decoded} = {};
is $plan->()->{reason}, 'missing_metadata',
    'incomplete inspection cannot authorize C1';
$result->{decoded} = $saved;
$add->( 'F', $bytes . '7:comment1:y10:created by1:a13:creation datei1e' . $info
);
$refresh->();
my $second = $db->{dbh}->selectrow_array(
                "SELECT hbid FROM torrent_occurrences WHERE path='F.torrent'" );
is $plan->()->{complete_variants}, 2, 'provenance ignored';
is $plan->( {$second => 1} )->{proposed_hbid}, $second,
    'managed preference breaks a completeness tie';
$add->( 'E', $bytes . '7:comment1:z' . $info );
$refresh->();
is $plan->()->{pass}, 'C', 'competing comments deferred';
ok !defined $plan->()->{proposed_hbid}, 'no provisional winner for C';

# Simulate a user-confirmed tracker without a built-in hostname rule.
my $tracker = $db->insert(
                          table   => 'trackers',
                          records => [ {name => 'Fixture', discovered_on => 1} ]
)->[0]{tracker_id};
my @urls;
for my $port ( 8001, 8002 ) {
  $db->insert(
               table   => 'tracker_endpoints',
               records => [
                            {
                             hostname      => 'custom.example',
                             scheme        => 'https',
                             port          => $port,
                             path_template => '/announce',
                             tracker_id    => $tracker,
                             discovered_on => 1}
               ] );
  my $address = "https://custom.example:$port/announce";
  push @urls, length( $address ) . ":" . $address;
}
my ( $first, $alternate ) = @urls;
my $primary = 'd8:announce' . $first;
my $suffix  = '4:infod4:name1:zee';
my $repeat  = '13:announce-listll' . $first . 'ee';
my $tiers   = '13:announce-listll' . $first . 'el' . $alternate . 'ee';
my $custom  = sub {
  $refresh->();
  my $report = HBClient::Keeper::Selection->plan( $db, $scan, $result );
  my ( $choice ) =
      grep { $_->{tracker_id} == $tracker } values %{$report->{plans}};
  return $choice;
};
$add->( 'RICH',   $primary . '7:comment1:a' . $suffix );
$add->( 'REPEAT', $primary . $repeat . $suffix );
my $single = $custom->();
is $single->{pass}, 'C2a', 'repeated endpoint adds no coverage';
is $db->{dbh}
    ->selectrow_array( 'SELECT path FROM torrent_occurrences WHERE hbid=?',
                       undef, $single->{proposed_hbid} ),
    'RICH.torrent', 'preserve richer description';
$add->( 'SECOND', 'd8:announce' . $alternate . $suffix );
my $split = $custom->();
is $split->{pass}, 'C2c', 'split endpoints permit provisional selection';
ok $split->{provisional}, 'proposal explicitly provisional';
is $split->{complete_variants}, 0, 'no complete physical representation';
is $split->{proposed_hbid}, $single->{proposed_hbid},
    'rich existing copy selected';
my $handle = $db->{dbh};
my ( $alternate_id ) =
    $handle->selectrow_array(
   'SELECT endpoint_id FROM tracker_endpoints WHERE tracker_id=? AND port=8002',
   undef, $tracker );
is_deeply $split->{omitted_endpoint_ids}, [$alternate_id],
    'missing endpoint identified without URL';
my ( $parent ) =
    $handle->selectrow_array(
              'SELECT relationship_id FROM torrent_trackers WHERE tracker_id=?',
              undef, $tracker );
$handle->do(
'DELETE FROM torrent_tracker_endpoints WHERE relationship_id=? AND endpoint_id=?',
  undef, $parent, $alternate_id );
my $missing =
    HBClient::Keeper::Selection->plan( $db, $scan, $result )->{plans}{$parent};
is $missing->{reason}, 'missing_endpoint_association',
    'occurrence evidence alone is insufficient';
ok !defined $missing->{proposed_hbid}, 'missing association blocks proposal';
$add->( 'PARTIAL', $primary . $tiers . $suffix );
is $custom->()->{pass}, 'C2c',
    'reinspection restores association, still no complete copy';
$add->( 'ALTRICH', 'd8:announce' . $alternate . '7:comment1:a' . $suffix );
my $tie = $custom->();
is $tie->{descriptive_variants}, 2, 'both rich variants eligible';
my ( $managed_id ) = $handle->selectrow_array(
          "SELECT hbid FROM torrent_occurrences WHERE path='ALTRICH.torrent'" );
my $preferred =
    HBClient::Keeper::Selection->plan( $db, $scan, $result, {$managed_id => 1} )
    ->{plans}{$parent};
is $preferred->{proposed_hbid}, $managed_id,
    'storage preference resolves provisional tie';
$add->( 'BOTH', $primary . $tiers . '7:comment1:a' . $suffix );
my $both = $custom->();
is $both->{pass}, 'C2b', 'independent tracker with full coverage';
is $db->{dbh}
    ->selectrow_array( 'SELECT path FROM torrent_occurrences WHERE hbid=?',
                       undef, $both->{proposed_hbid} ),
    'BOTH.torrent', 'existing tiered copy proposed';
$add->( 'CONFLICT', $primary . '7:comment1:b' . $suffix );
is $custom->()->{pass}, 'C',
    'endpoint coverage cannot override conflicting metadata';
is $db->{dbh}->selectrow_array(
           'SELECT count(keeper_hbid) FROM torrent_trackers WHERE tracker_id=?',
           undef, $tracker ),
    0, 'C2 never designates keepers';

# Repeated announcements, copies and tiers should all converge on one
# association per endpoint, independently of any keeper designation.
my $dbh = $db->{dbh};
my ( $relationship ) =
    $dbh->selectrow_array(
              'SELECT relationship_id FROM torrent_trackers WHERE tracker_id=?',
              undef, $tracker );
my $table = 'torrent_tracker_endpoints';
my $rows = $db->select(
               table  => $table,
               fields => [qw(relationship_id endpoint_id status tier position)],
               where  => {relationship_id => $relationship} );
is scalar @$rows, 2, 'two distinct endpoint associations';
my ( $one, $two ) = map { $_->{endpoint_id} } @$rows;
my $key = {relationship_id => $relationship, endpoint_id => $one};
$db->update(
             table => $table,
             where => $key,
             set   => {
                     status       => 'ACTIVE',
                     tier         => 1,
                     position     => 1,
                     last_result  => 'UNREGISTERED',
                     last_attempt => 100,
                     last_success => 90
             } );
is $dbh->selectrow_array(
                  'SELECT status FROM torrent_trackers WHERE relationship_id=?',
                  undef, $relationship ),
    'PENDING', 'endpoint response remains local';
my $reject = sub ( $sql, $why, @args ) {
  eval { $dbh->do( $sql, undef, @args ) };
  like $@, qr/constraint failed/i, $why;
};
for my $bad (
              "tier=NULL",                 "position=NULL",
              "tier=0",                    "position=-1",
              "status='UNKNOWN'",          "last_result='NONSENSE'",
              "last_seen=discovered_on-1", "last_success=101",
              "last_attempt=NULL" )
{
  $reject->(
"UPDATE torrent_tracker_endpoints SET $bad WHERE relationship_id=? AND endpoint_id=?",
    "reject $bad", $relationship, $one );
}
for my $bad ( "status='ACTIVE'", "tier=1,position=1", "position=1", "tier=1" ) {
  $reject->(
"UPDATE torrent_tracker_endpoints SET $bad WHERE relationship_id=? AND endpoint_id=?",
    "reject $bad on second endpoint", $relationship, $two );
}
my $insert =
'INSERT INTO torrent_tracker_endpoints(relationship_id,tracker_id,endpoint_id,discovered_on) VALUES(?,?,?,1)';
$reject->( $insert, 'duplicate association', $relationship, $tracker, $one );
$reject->( $insert, 'foreign relationship',  1,             $tracker, $one );
$reject->( $insert, 'foreign endpoint',      $relationship, $tracker, 1 );
$reject->(
           'DELETE FROM tracker_endpoints WHERE endpoint_id=?',
           'endpoint protected', $one );
$reject->(
           'DELETE FROM torrent_trackers WHERE relationship_id=?',
           'relationship protected',
           $relationship );
$dbh->do(
'UPDATE torrent_tracker_endpoints SET discovered_on=1,last_seen=2 WHERE relationship_id=?',
  undef, $relationship );
$refresh->();
my $updated = $db->select(
                     table  => $table,
                     fields => [qw(last_seen status last_result tier position)],
                     where  => $key
)->[0];
cmp_ok delete $updated->{last_seen}, '>', 2,
    'rediscovery refreshes association';
is_deeply $updated,
    {
     status      => 'ACTIVE',
     last_result => 'UNREGISTERED',
     tier        => 1,
     position    => 1
    },
    'rediscovery preserves ordering, disposition and responses';

# Independently recognized owner, two historical domains and one current copy.
my $address = 'https://tracker.empornium.sx/announce';
my $emp     = sub ( $label, $domain, $number, $extra = '', $metadata = '' ) {
  my $comment = "https://www.empornium.$domain/torrents.php?id=$number";
  $add->(
          $label,
          'd8:announce'
              . length( $address )
              . ":$address"
              . '7:comment'
              . length( $comment )
              . ":$comment"
              . $extra
              . '4:infod4:name1:pe'
              . $metadata . 'e' );
};
my $review = sub {
  $refresh->();
  my ( $owner ) = $dbh->selectrow_array(
                     "SELECT tracker_id FROM trackers WHERE name='Empornium'" );
  my $report = HBClient::Keeper::Selection->plan( $db, $scan, $result );
  my ( $proposal ) =
      grep { $_->{tracker_id} == $owner } values %{$report->{plans}};
  return $proposal;
};
$emp->( 'IS', 'is', 31 );
$emp->( 'ME', 'me', 31 );
is $review->()->{reason}, 'comment_reconstruction',
    'no existing corrected copy';
$emp->( 'SX', 'sx', 31 );
my $proposal = $review->();
is $proposal->{pass}, 'C3a', 'confirmed domain equivalence';
is $dbh->selectrow_array( 'SELECT path FROM torrent_occurrences WHERE hbid=?',
                          undef, $proposal->{proposed_hbid} ),
    'SX.torrent', 'current original wins';
is $dbh->selectrow_array(
"SELECT count(*) FROM domain_replacements WHERE scope='TRACKER' AND context='METADATA' AND status='CONFIRMED' AND last_applied IS NULL"
), 4, 'seed website and imghost rules once without applying';
my $resolver = HBClient::Torrent::Domains->new( $db );
is $resolver->resolve(
                       'www.empornium.me',
                       context    => 'COMMENT',
                       tracker_id => $tracker
)->{disposition}, 'UNCHANGED', 'other tracker untouched';
$emp->( 'LABEL', 'me', 31, '8:encoding1:z' );
is $review->()->{pass}, 'C3a',
    'unexpected declaration does not block corrected copy';
$emp->( 'RICHME', 'me', 31, '8:encoding1:z5:extra1:x' );
is $review->()->{reason}, 'incomplete_corrected_copy',
    'preserve richer old representation';
$emp->( 'RICHSX', 'sx', 31, '8:encoding1:z5:extra1:x' );
is $review->()->{pass}, 'C3a', 'complete corrected representation now exists';
$dbh->do( "UPDATE domain_replacements SET status='DISABLED'" );
is $review->()->{pass}, 'C', 'disabled rules stay disabled';
$dbh->do( "UPDATE domain_replacements SET status='CONFIRMED'" );

my $images = sub ( $host, $thumbnail = 'fapping.empornium.sx' ) {
  my $cover       = "https://$host/full.jpg";
  my $description = "[url=$cover][img]https://$thumbnail/thumb.jpg[/img][/url]";
  return
        '8:metadatad9:cover url'
      . length( $cover )
      . ":$cover"
      . '11:description'
      . length( $description )
      . ":$description" . 'e';
};
$emp->( 'OLDIMG', 'me', 31, '5:extra1:x', $images->( 'hamster.is' ) );
$emp->( 'NEWIMG', 'sx', 31, '',           $images->( 'hamsterimg.net' ) );
is $review->()->{reason}, 'image_reconstruction',
    'missing extra field still requires reconstruction';
$emp->( 'FULLIMG', 'sx', 31, '5:extra1:x', $images->( 'hamsterimg.net' ) );
my $image_plan = $review->();
is $image_plan->{pass}, 'C3b', 'joint comment, cover and BBCode correction';
is $dbh->selectrow_array( 'SELECT path FROM torrent_occurrences WHERE hbid=?',
                          undef, $image_plan->{proposed_hbid} ),
    'FULLIMG.torrent', 'only complete unchanged original';
$dbh->do(
"UPDATE domain_replacements SET status='DISABLED' WHERE source_context='METADATA'"
);
is $review->()->{pass}, 'C', 'preference alone cannot replace image links';
$dbh->do( "UPDATE domain_replacements SET status='CONFIRMED'" );
my $image_owner = $dbh->selectrow_array(
                     "SELECT tracker_id FROM trackers WHERE name='Empornium'" );
my $original = 'https://hamster.is:8443/a.jpg?x=1#p';
my $example = {
  outer => {
    metadata => {
      description =>
"[img]${original}[/img] [url=https://fapping.empornium.sx/full]view[/url]"
    }
  }};
my $comparison =
    HBClient::Keeper::Selection::_image_projection(
                                                   $resolver,
                                                   {tracker_id => $image_owner},
                                                   {sample     => $example},
                                                   {sample     => 1} );
is $comparison->{records}{sample}{outer}{metadata}{description},
'[img]https://hamsterimg.net:8443/a.jpg?x=1#p[/img] [url=https://fapping.empornium.sx/full]view[/url]',
    'only authorized hostname changes';
is $example->{outer}{metadata}{description},
    "[img]${original}[/img] [url=https://fapping.empornium.sx/full]view[/url]",
    'original remains unchanged';
$emp->( 'OTHERTHUMB', 'sx', 31, '',
        $images->( 'hamsterimg.net', 'hamsterimg.net' ) );
is $review->()->{pass}, 'C', 'different thumbnail host remains distinct';
$dbh->do( "DELETE FROM torrent_occurrences WHERE path='OTHERTHUMB.torrent'" );
delete $scan->{files}{"$root/OTHERTHUMB.torrent"};
is $review->()->{pass}, 'C3b', 'isolated thumbnail conflict removed';
$emp->( 'DIFFERENT', 'sx', 32 );
is $review->()->{pass}, 'C', 'different ID remains unresolved';
is $dbh->selectrow_array(
"SELECT count(keeper_hbid) FROM torrent_trackers JOIN trackers USING(tracker_id) WHERE name='Empornium'"
), 0, 'C3a never designates';

# Remove only synthetic occurrences in the disposable fixture.
$dbh->do(
"DELETE FROM torrent_occurrences WHERE path IN ('SECOND.torrent','PARTIAL.torrent','BOTH.torrent','ALTRICH.torrent')"
);
is $dbh->selectrow_array(
'SELECT count(DISTINCT endpoint_id) FROM torrent_announces JOIN tracker_endpoints USING(endpoint_id) WHERE tracker_id=?',
  undef,
  $tracker
    ),
    1, 'one endpoint remains in physical evidence';
is $dbh->selectrow_array(
       'SELECT count(*) FROM torrent_tracker_endpoints WHERE relationship_id=?',
       undef, $relationship ),
    2, 'both associations survive occurrence retirement';
$reject->(
'DELETE FROM tracker_endpoints WHERE endpoint_id=(SELECT endpoint_id FROM tracker_endpoints WHERE tracker_id=? AND port=8002)',
  'retained association alone protects endpoint',
  $tracker );
open my $changed, '>>', "$root/D.torrent" or die $!;
print $changed 'x';
close $changed;
is $plan->()->{reason}, 'changed', 'post-scan mutation blocked';
is $db->{dbh}->selectrow_array(
           'SELECT keeper_hbid FROM torrent_trackers WHERE relationship_id=1' ),
    1, 'existing designation intact';
$db->close;

# Exercise completeness independently from filesystem ranking.
my $winners = sub ( $left, $right ) {
  my $ih = 'a' x 40;
  my $variants =
      {a => {ih => $ih, outer => $left}, b => {ih => $ih, outer => $right}};
  my $complete =
      HBClient::Keeper::Selection::_complete_variants( $variants, $ih,
                                                       {a => 1, b => 1} );
  return [ sort keys %$complete ];
};
is_deeply $winners->(
                      {metadata => {taglist => [qw(x y x)]}},
                      {metadata => {taglist => [qw(y x)]}}
    ),
    [qw(a b)], 'tag order and exact duplicates ignored';
is_deeply $winners->(
                      {metadata => {taglist => ['x']}},
                      {metadata => {taglist => [qw(x y)]}}
    ),
    ['b'], 'full tag union required';
is_deeply $winners->(
                      {metadata => {taglist => ['x']}},
                      {metadata => {taglist => ['X']}}
    ),
    [], 'case-sensitive tags remain distinct';
is_deeply $winners->(
                      {metadata => {title => 'a'}},
                      {metadata => {title => 'a', unknown => {key => '0'}}}
    ),
    ['b'], 'nested unfamiliar values retained';
is_deeply $winners->( {'metadata.title' => 'a'}, {metadata => {title => 'a'}} ),
    [], 'dictionary paths do not collide';
is_deeply $winners->(
                      {metadata => {'created by' => 'a'}},
                      {metadata => {'created by' => 'b'}}
    ),
    [], 'provenance skip applies only at root';
is_deeply $winners->(
                      {'announce-list' => [ ['a'], ['b'] ]},
                      {'announce-list' => [ ['b'], ['a'] ]}
    ),
    [], 'announce tiers retain order';
is_deeply $winners->( {comment => 'a'}, {metadata => {title => 'b'}} ), [],
    'complementary fields have no winner';
is_deeply $winners->( {x => [ 'a', 'b' ]}, {x => [ 'b', 'a' ]} ), [],
    'unknown list order preserved';
my $year = '2025';
is_deeply $winners->(
                      {metadata => {taglist => [ \$year, '2025' ]}},
                      {metadata => {taglist => ['2025']}}
    ),
    [qw(a b)], 'integer and text share tag membership';
is_deeply $winners->(
                      {metadata => {taglist => [ \$year ]}},
                      {metadata => {taglist => ['02025']}}
    ),
    [], 'leading zeros remain distinct';
is_deeply $winners->(
                      {metadata => {other => [ \$year ]}},
                      {metadata => {other => ['2025']}}
    ),
    [], 'other bencoded types still distinct';
is_deeply $winners->( {encoding => 'UTF-8'}, {} ), [qw(a b)],
    'declaration optional';
is_deeply $winners->( {encoding => 'other'}, {encoding => 'UTF-8'} ),
    [qw(a b)], 'conflicting declarations do not affect ranking';
is_deeply $winners->( {metadata => {encoding => 'UTF-8'}}, {} ), ['a'],
    'nested encoding remains significant';
done_testing;
