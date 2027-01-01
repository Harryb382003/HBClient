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
is $split->{reason}, 'incomplete_endpoint_coverage',
    'distinct port requires coverage';
ok !defined $split->{proposed_hbid}, 'no synthesized keeper';
$add->( 'PARTIAL', $primary . $tiers . $suffix );
is $custom->()->{pass}, 'C', 'coverage and metadata must coexist';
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
done_testing;
