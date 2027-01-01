use v5.40;
use common::sense;
use feature qw(signatures);
use Test::More;
use File::Temp qw(tempdir);
use HBClient::DB::Core;
use HBClient::Scheduler::Backup;

local $ENV{HOME} = tempdir( CLEANUP => 1 );

my $root      = tempdir( CLEANUP => 1 );
my $available = 100000000;
my ( $during_probe, $nested );
my $probes = 0;
my %options = (
  root                  => $root,
  backup_interval       => '1h',
  backup_operations     => 2,
  backup_retry_interval => '30s',
  early_rotation        => 0,
  backup_qty            => 10,
  space_probe           => sub {
    ++$probes;
    if ( $during_probe ) {
      my $callback = $during_probe;
      undef $during_probe;
      $nested = $callback->();
    }
    return ( 100000000, $available );
  } );
my $db = HBClient::DB::Core->new( %options );
$db->db_create;
my $now       = time;
my $clock     = sub { return $now };
my $scheduler = HBClient::Scheduler::Backup->new( db => $db, clock => $clock );
my $other     = HBClient::Scheduler::Backup->new( db => $db, clock => $clock );
$now = $scheduler->status->{baseline_epoch};
sub inventory { my @files = glob "$root/backups/*.db"; return scalar @files; }
my $activity = sub {
  $db->transaction(
    sub {
      $db->{dbh}->do( 'CREATE TABLE IF NOT EXISTS activity (n INTEGER)' );
      $db->{dbh}->do( 'INSERT INTO activity VALUES (1),(2)' );
      return {ok => 1};
    },
    operations => 2 );
};
ok !$scheduler->run->{attempted}, 'nothing due';
$now += 3600;
$during_probe = sub { return $other->run };
my $idle = $scheduler->run;
is $idle->{disposition}, 'COMPLETED', 'idle interval publishes';
is_deeply $idle->{reasons}, ['interval'], 'time alone';
ok -f $idle->{path} && -f "$idle->{path}.json", 'snapshot and checksum';
is $nested->{disposition}, 'DEFERRED', 'nested scheduler deferred';
ok !$other->run->{attempted}, 'second scheduler sees completion';
is inventory(), 1, 'one snapshot';
++$now;
$activity->();
my $active = $scheduler->run;
is_deeply $active->{reasons}, ['operations'], 'activity alone';
is inventory(), 2, 'activity publishes';
$now += 10800;
$activity->();
my $both = $scheduler->run;
is_deeply $both->{reasons}, [qw(interval operations)], 'both triggers';
ok !$scheduler->run->{attempted}, 'no catch-up loop';
is inventory(), 3, 'one snapshot for simultaneous triggers';

$now += 3600;
$activity->();
my $before = $db->backup_state;
$available = 0;
my $failed = $scheduler->run;
is $failed->{disposition}, 'FAILED', 'insufficient capacity';
ok $failed->{retry_persisted}, 'retry saved';
is $failed->{retry_after_epoch}, $now + 30, 'deadline from failure';
is_deeply $db->backup_state, $before, 'failure preserves both thresholds';
$activity->();
my $checks = $probes;

for ( 1 .. 10 ) {
  is $other->run->{disposition}, 'RETRY_WAIT',
      'additional activity cannot bypass delay';
}
is $probes,     $checks, 'no additional capacity checks';
is inventory(), 3,       'failed attempt published nothing';
$db->close;
$available = 100000000;
$db        = HBClient::DB::Core->new( %options );
$db->initialize;
$scheduler = HBClient::Scheduler::Backup->new( db => $db, clock => $clock );
$now += 29;
is $scheduler->run->{retry_seconds_remaining}, 1, 'restart respects delay';
$available = 0;
++$now;
is $scheduler->run->{disposition}, 'FAILED',       'retry fails at boundary';
is $scheduler->run->{retry_seconds_remaining}, 30, 'failure renews delay';
$available = 100000000;
$now += 30;
is $scheduler->run->{disposition}, 'COMPLETED', 'retry succeeds at boundary';
is $scheduler->run->{disposition}, 'WAITING',   'no duplicate after recovery';
is inventory(),                    4,           'exactly one retry snapshot';
ok !defined $scheduler->status->{retry_after_epoch}, 'retry cleared';
$now += 3600;
$available = 0;
is $scheduler->run->{disposition}, 'FAILED', 'another failure';
$available = 100000000;
$db->backup( clock => $clock );
ok !defined $scheduler->status->{retry_after_epoch},
    'manual backup clears delay';
ok !$scheduler->run->{attempted}, 'manual success satisfies scheduler';
$now += 3600;
$db->{dbh}->do(
q{CREATE TEMP TRIGGER reject_retry BEFORE UPDATE OF retry_after_epoch ON backup_state
 BEGIN SELECT RAISE(ABORT,'retry storage unavailable'); END} );
{
  no warnings 'redefine';
  local *DBI::db::sqlite_backup_to_file = sub { die "snapshot copy failed\n" };
  my $copy = $scheduler->run;
  like $copy->{message}, qr/snapshot copy failed/,
      'original backup error survives bookkeeping failure';
  ok !$copy->{retry_persisted}, 'reports storage failure';
  like $copy->{retry_error}, qr/retry storage unavailable/,
      'separate bookkeeping error';
}
is inventory(), 5, 'failed copy leaves no published snapshot';
is $scheduler->run->{disposition}, 'RETRY_WAIT',
    'writer enforces delay in memory';
$db->{dbh}->do( 'DROP TRIGGER reject_retry' );
$now += 30;
is $scheduler->run->{disposition}, 'COMPLETED',
    'writer recovers after storage returns';
ok !defined $scheduler->status->{retry_after_epoch}, 'memory fallback cleared';
$db->close;
done_testing;
