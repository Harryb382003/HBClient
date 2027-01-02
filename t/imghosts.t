use v5.40;
use common::sense;

use File::Copy qw(copy);
use File::Temp qw(tempdir);
use Test::More;
use feature qw(signatures);

use HBClient::DB::Core;
use HBClient::Imghosts;
use HBClient::Injector::Domains;
use HBClient::Torrent::Domains;

local $ENV{HOME} = tempdir( CLEANUP => 1 );
my $root = tempdir( CLEANUP => 1 );
my $old  = tempdir( CLEANUP => 1 );
for my $path ( glob 'share/migrations/*.sql' ) {
  unless ( $path =~ /(?:0019|0020)_/ ) { copy( $path, $old ) or die $!; }
}
my $legacy = HBClient::DB::Core->new( root => $root, migrations => $old );
$legacy->db_create;
my $ids = $legacy->insert(
     table   => 'trackers',
     records => [ map { {name => $_, discovered_on => 1} } qw(Empornium Other) ]
);
my ( $emp, $other ) = map { $_->{tracker_id} } @$ids;
$legacy->insert(
                 table   => 'tracker_endpoints',
                 records => [
                              {
                               tracker_id    => $emp,
                               scheme        => 'https',
                               hostname      => 'tracker.empornium.sx',
                               port          => 443,
                               path_template => '/announce',
                               discovered_on => 1}
                 ] );
$legacy->insert(
   table   => 'domains',
   records => [ {hostname => 'hamster.is', discovered_on => 1, last_seen => 2} ]
);
$legacy->close;
my $db = HBClient::DB::Core->new( root => $root );
is $db->initialize->{schema_version}, 20, 'populated v18 migration';
my $hosts = HBClient::Imghosts->new( $db );
my $seed  = sub { HBClient::Injector::Domains->retain( $db, {} ); };
$seed->();
$seed->();
my $h = $db->{dbh};
is $h->selectrow_array(
               "SELECT last_seen FROM domains WHERE hostname='hamster.is'" ), 2,
    'seed preserves actual acquisition time';
my $list = $hosts->choices( $emp );
is_deeply [ map { [ @$_{qw(imghost role status)} ] } @$list ],
    [
      [ 'fapping.empornium.sx',    'ALTERNATIVE', 'ACTIVE' ],
      [ 'hamster.is',              'HISTORICAL',  'LOST' ],
      [ 'hamsterimg.net',          'PREFERRED',   'ACTIVE' ],
      [ 'jerking.empornium.ph',    'HISTORICAL',  'QUARANTINED' ],
      [ 'schlicking.empornium.sx', 'PENDING',     'QUARANTINED' ]
    ],
    'seed once, independent role and disposition';
my ( $lost, $target, $quarantined ) = map { $_->{imghost_id} } @$list[ 1 .. 3 ];
my $resolver = HBClient::Torrent::Domains->new( $db );

ok $list->[-1]{blocked}, 'pending host quarantined';
is $h->selectrow_array(
   "SELECT count(confirmed_on) FROM tracker_imghosts WHERE role='PENDING'" ), 0,
    'pending host unconfirmed';
for my $context ( qw(COVER_URL DESCRIPTION) ) {
  is $resolver->resolve(
                         'fapping.empornium.sx',
                         tracker_id => $emp,
                         context    => $context
  )->{disposition}, 'UNCHANGED', 'active alternative stays intact';
  is $resolver->resolve(
                         'schlicking.empornium.sx',
                         tracker_id => $emp,
                         context    => $context
  )->{disposition}, 'BLOCKED', 'no speculative replacement';
}
for my $source ( qw(hamster.is jerking.empornium.ph) ) {
  for my $context ( qw(COVER_URL DESCRIPTION) ) {
    is $resolver->resolve(
                           $source,
                           tracker_id => $emp,
                           context    => $context
    )->{replacement}, 'hamsterimg.net', 'approved metadata replacement';
  }
  is $resolver->resolve(
                         "sub.$source",
                         tracker_id => $emp,
                         context    => 'COVER_URL'
  )->{disposition}, 'BLOCKED', 'exact host only';
  is $resolver->resolve(
                         $source,
                         tracker_id => $other,
                         context    => 'DESCRIPTION'
  )->{disposition}, 'BLOCKED', 'no cross-tracker authority';
  is $resolver->resolve(
                         $source,
                         tracker_id => $emp,
                         context    => 'ANNOUNCE'
  )->{disposition}, 'BLOCKED', 'no announce authority';
}
my $reject = sub ( $code, $why ) {
  eval { $code->() };
  ok $@, $why;
};
my $link = sub ( %args ) {
  $db->insert(
               table   => 'tracker_imghosts',
               records => [
                            {
                             tracker_id    => $other,
                             imghost_id    => $target,
                             discovered_on => 10,
                             %args}
               ] );
};
for my $bad (
              {tracker_id    => 9999},
              {imghost_id    => 9999},
              {role          => 'invalid'},
              {role          => 'PREFERRED'},
              {role          => 'ALTERNATIVE'},
              {role          => 'HISTORICAL'},
              {discovered_on => -1},
              {modified_on   =>  9},
              {confirmed_on  => 9} )
{
  $reject->( sub { $link->( %$bad ) }, 'invalid association' );
}
$link->();
is $hosts->choices( $other )->[0]{role}, 'PENDING',
    'same host, independent pending decision';
$reject->( sub { $link->() }, 'duplicate rejected' );
$hosts->prefer( $other, 'hamsterimg.net' );
my $new = $hosts->prefer( $other, 'IMG.Example.org.' )->{imghost_id};
is $hosts->choices( $other )->[0]{role}, 'ALTERNATIVE', 'old choice demoted';
is $hosts->choices( $other )->[1]{role}, 'PREFERRED',   'new host selected';
is $hosts->choices( $other )->[1]{status}, 'UNKNOWN',
    'no network status inferred';
$reject->(
  sub {
    $link->(
             tracker_id   => $emp,
             imghost_id   => $new,
             role         => 'PREFERRED',
             confirmed_on => 10 );
  },
  'two preferred forbidden' );
for my $bad (
  qw(https://bad.example/path invalid..example sub.hamster.is jerking.empornium.ph)
    )
{
  $reject->( sub { $hosts->prefer( $other, $bad ) },
             'invalid or unsafe hostname' );
}
$reject->(
          sub { $h->do( 'DELETE FROM domains WHERE domain_id=?', undef, $new ) }
          ,
          'domain restrict' );
$reject->(
      sub { $h->do( 'DELETE FROM trackers WHERE tracker_id=?', undef, $other ) }
      ,
      'tracker restrict' );
$h->do(
"CREATE TEMP TRIGGER failchange BEFORE INSERT ON tracker_imghosts BEGIN SELECT RAISE(ABORT,'forced'); END"
);
$reject->( sub { $hosts->prefer( $other, 'fail.example.org' ) },
           'forced failure' );
$h->do( 'DROP TRIGGER failchange' );
is $hosts->choices( $other )->[1]{role}, 'PREFERRED',
    'old role restored on rollback';
is $h->selectrow_array(
          "SELECT count(*) FROM domains WHERE hostname='fail.example.org'" ), 0,
    'new domain rolled back too';
$db->update(
             table => 'tracker_imghosts',
             where => {tracker_id => $emp,       imghost_id  => $lost},
             set   => {role       => 'REJECTED', modified_on => time} );
$h->do(
"UPDATE domain_replacements SET status='DISABLED' WHERE source_context='METADATA'"
);
$seed->();
is $hosts->choices( $emp )->[1]{role}, 'REJECTED', 'persistent rejection';
is $h->selectrow_array(
"SELECT count(*) FROM domain_replacements WHERE source_context='METADATA' AND status='DISABLED'"
), 2, 'disabled decisions retained';
$db->update(
             table => 'domains',
             where => {domain_id => $target},
             set   => {status    => 'QUARANTINED', status_changed_on => time} );
$seed->();
my $preferred = $hosts->choices( $emp )->[2];
is $preferred->{role}, 'PREFERRED', 'preference retained';
ok $preferred->{blocked}, 'quarantine overrides use';
$hosts->prefer( $emp, 'img.example.org' );
$seed->();
is $h->selectrow_array(
"SELECT imghost_id FROM tracker_imghosts WHERE tracker_id=? AND role='PREFERRED'",
  undef,
  $emp
    ),
    $new, 'rescan respects new preferred host';
is $h->selectrow_array( 'SELECT count(last_applied) FROM domain_replacements' ),
    0, 'preference never applies rules';
$db->verify;
$db->close;
done_testing;
