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
is $plan->()->{pass}, 'C', 'metadata conflict deferred';
ok !defined $plan->()->{proposed_hbid}, 'no provisional winner for C';
open my $changed, '>>', "$root/D.torrent" or die $!;
print $changed 'x';
close $changed;
is $plan->()->{reason}, 'changed', 'post-scan mutation blocked';
is $db->{dbh}->selectrow_array(
           'SELECT keeper_hbid FROM torrent_trackers WHERE relationship_id=1' ),
    1, 'existing designation intact';
$db->close;
done_testing;
