use v5.40;
use common::sense;

use File::Temp qw(tempdir);
use Test::More;
use feature qw(signatures);

use HBClient::DB::Core;
use HBClient::Scheduler::Backup;
use HBClient::Torrent::Identity ();

local $ENV{HOME} = tempdir( CLEANUP => 1 );

my $now       = time;
my $clock     = sub { return $now };
my $available = 100000000;
my %settings = (
                 backup_interval       => 0,
                 backup_operations     => 0,
                 backup_retry_interval => '10s',
                 sql_batch_size        => 1,
                 space_probe => sub { return ( 100000000, $available ) } );
my $root = tempdir( CLEANUP => 1 );
my $db   = HBClient::DB::Core->new( root => $root, %settings );
$db->db_create;
my $scheduler = HBClient::Scheduler::Backup->new( db => $db, clock => $clock );
ok !$scheduler->run->{attempted}, 'open alone does not signal readiness';
$db->transaction(
  sub {
    is $scheduler->run( ready => 1 )->{disposition}, 'DEFERRED',
        'cannot mark ready in a transaction';
    return {ok => 1};
  } );
my $startup = $scheduler->run( ready => 1 );
is_deeply $startup->{reasons}, ['startup'], 'startup independently enabled';
ok -f $startup->{path}, 'startup snapshot published';
my $other = HBClient::Scheduler::Backup->new( db => $db, clock => $clock );
ok !$other->run( ready => 1 )->{attempted}, 'ready once per writer session';
$db->close;
$db->initialize;
is $scheduler->run( ready => 1 )->{disposition}, 'COMPLETED',
    'restarted writer gets a new startup';
my $dbh = $db->{dbh};
$dbh->do( 'CREATE TABLE items(ih TEXT PRIMARY KEY, n INTEGER)' );
my %records = map { ( $_ x 40 ) => {n => 1} } qw(a b c);
my %callbacks = (
  validate => \&HBClient::Torrent::Identity::validate,
  write    => sub( $ih, $record ) {
    $dbh->do( 'INSERT OR REPLACE INTO items VALUES(?,?)',
              undef, $ih, $record->{n} );
    return {ih => $ih};
  },
  read => sub ( $identities ) {
    my $keys = [ map { $identities->{$_}{ih} } sort keys %$identities ];
    my %rows;
    for my $ih ( @$keys ) {
      $rows{$ih} =
          $dbh->selectrow_hashref( 'SELECT n FROM items WHERE ih=?',
                                   undef, $ih );
    }
    return \%rows;
  } );
$db->verified_batches( \%records, %callbacks );
ok !$scheduler->run->{attempted}, 'ordinary batches do not signal import';
$db->verified_batches( {}, %callbacks, bulk_import => 1 );
ok !$scheduler->run->{attempted}, 'empty import skipped';
eval {
  $db->verified_batches(
    \%records,
    %callbacks,
    bulk_import => 1,
    write       => sub( $ih, $record ) {
      if ( $ih eq 'b' x 40 ) { die "import aborted\n"; }
      return $callbacks{write}->( $ih, $record );
    } );
};
like $@, qr/import aborted/, 'partial import failed';
ok !$scheduler->run->{attempted}, 'aborted import does not signal completion';
$records{'b' x 40}{n} = 42;
my $report = $db->verified_batches( \%records, %callbacks, bulk_import => 1 );
is $report->{batches}, 3, 'three committed batches';
my $import = $scheduler->run;
is_deeply $import->{reasons}, ['import'], 'single import reason';
ok -f $import->{path},        'post-import snapshot';
ok !$other->run->{attempted}, 'import consumed once';
$db->close;

my $restored = HBClient::DB::Core->new( root => tempdir( CLEANUP => 1 ),
                                        %settings, backup_operations => 1 );
$restored->db_restore( $import->{path} );
is scalar $restored->{dbh}->selectrow_array( "SELECT sum(n) FROM items" ), 44,
    'snapshot includes final import contents';
my $after = HBClient::Scheduler::Backup->new( db => $restored );
$restored->transaction(
  sub {
    $restored->{dbh}->do( 'UPDATE items SET n=10' );
    return {ok => 1};
  },
  operations => 1 );
is $after->run->{blocked_by}, 'recovery_in_progress',
    'periodic backup waits for reconciliation';
my $recovery = $after->run( ready => 1 );
is_deeply $recovery->{reasons}, [qw(operations startup recovery)],
    'startup, activity and recovery coalesce';
ok -f $recovery->{path},                    'post-recovery snapshot';
ok !$after->run( ready => 1 )->{attempted}, 'no repeated recovery backup';
$restored->close;
my $disabled = HBClient::DB::Core->new(
                                        root => tempdir( CLEANUP => 1 ),
                                        %settings,
                                        backup_on_startup     => 0,
                                        backup_after_recovery => 0,
                                        backup_after_import   => 0 );
$disabled->db_restore( $recovery->{path} );
$dbh = $disabled->{dbh};
is scalar $dbh->selectrow_array( 'SELECT sum(n) FROM items' ), 30,
    'recovery snapshot contains reconciliation';
my $disabled_scheduler = HBClient::Scheduler::Backup->new( db => $disabled );
ok !$disabled_scheduler->run( ready => 1 )->{attempted},
    'recovery and startup disabled';
$disabled->verified_batches( \%records, %callbacks, bulk_import => 1 );
ok !$disabled_scheduler->run->{attempted}, 'import disabled';
$disabled->close;
my $rebuilt = HBClient::DB::Core->new( root => tempdir( CLEANUP => 1 ),
                                       %settings, backup_on_startup => 0 );
is $rebuilt->db_rebuild( backup_dir => "$root/backups" )->{disposition},
    'RESTORED', 'rebuild from inventory';
my $rebuilt_scheduler = HBClient::Scheduler::Backup->new( db => $rebuilt );
is_deeply $rebuilt_scheduler->run( ready => 1 )->{reasons}, ['recovery'],
    'recovery without startup';
$rebuilt->close;

$db = HBClient::DB::Core->new( root => $root,
                               %settings, backup_on_startup => 0 );
$db->initialize;
$dbh       = $db->{dbh};
$scheduler = HBClient::Scheduler::Backup->new( db => $db, clock => $clock );
ok !$scheduler->run( ready => 1 )->{attempted}, 'startup disabled';
$db->verified_batches( \%records, %callbacks, bulk_import => 1 );
$available = 0;
is $scheduler->run->{disposition}, 'FAILED', 'import snapshot failed';
$db->close;
$available = 100000000;
$db->initialize;
is $scheduler->run( ready => 1 )->{disposition}, 'RETRY_WAIT',
    'event-only retry survives restart';
$now += 10;
my $retry = $scheduler->run;
is_deeply $retry->{reasons}, ['import'], 'retry retains import reason';
is $retry->{disposition}, 'COMPLETED', 'event retry succeeds';
ok !$scheduler->run->{attempted}, 'retry cleared';
$db->close;
done_testing;
