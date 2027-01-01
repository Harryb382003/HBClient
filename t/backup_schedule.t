use v5.40;
use common::sense;

use File::Temp qw(tempdir);
use Test::More;
use feature qw(signatures);

use HBClient::Config;
use HBClient::DB::Core;
use HBClient::Scheduler::Backup;
use HBClient::Torrent::Identity ();

local $ENV{HOME} = tempdir( CLEANUP => 1 );

my $root = tempdir( CLEANUP => 1 );
open my $config, '>', "$root/.hbclientrc" or die $!;
print {$config} "[backup]\nbackup_interval=1h\nbackup_operations=3\n";
close $config;
my $available = 100000000;
my $db = HBClient::DB::Core->new(
                        root        => $root,
                        config_path => "$root/.hbclientrc",
                        space_probe => sub { return ( 100000000, $available ); }
);
my $now       = 0;
my $clock     = sub { return $now; };
my $scheduler = HBClient::Scheduler::Backup->new( db => $db, clock => $clock );
eval { $scheduler->status };
like $@, qr/Database closed/, 'closed writer rejected';
$db->db_create;
my ( $created ) =
    $db->{dbh}->selectrow_array( 'SELECT created_on FROM database_info' );
$now = $created;
my $empty = $scheduler->status;
is $empty->{disposition}, 'WAITING', 'fresh database begins at creation';
is $empty->{deadline_epoch}, $created + 3600,
    'first deadline from profile interval';
is $empty->{operations_remaining}, 3, 'profile activity threshold';
$db->close;
$db->initialize;
$now = $created + 3599;
is $scheduler->status->{seconds_remaining}, 1,
    'restart does not reset deadline';
ok !$scheduler->due, 'not yet due';
++$now;
is_deeply $scheduler->status->{reasons}, ['interval'],
    'idle before first backup';
ok !-d "$root/backups", 'queries do not create snapshots';

# A real backup fixes the baseline. Advance only the scheduler clock.
$db->backup;
my $baseline = $db->backup_state;
my $epoch    = $baseline->{last_backup_epoch};
$now = $epoch - 1;
is $scheduler->status->{elapsed_seconds}, 0,
    'backward clock never produces negative age';
ok !$scheduler->due, 'clock reversal does not trigger an interval';
$now = $epoch + 3599;
ok !$scheduler->due, 'idle just below threshold';
++$now;
my $idle = $scheduler->status;
is $idle->{disposition},             'DUE', 'idle exactly at deadline';
is $idle->{operations_since_backup}, 0,     'no operations required';
is $idle->{overdue_seconds},         0,     'due without being late';
is_deeply $idle->{reasons}, ['interval'], 'time trigger only';
$now += 7200;
is $scheduler->status->{overdue_seconds}, 7200,
    'multiple missed intervals give one overdue decision';
ok $scheduler->due, 'checking does not consume obligation';
is_deeply $db->backup_state, $baseline,
    'decisions leave persistent state alone';
is $db->backup_status->{count}, 1, 'no implicit backup execution';

my $disabled =
    HBClient::Scheduler::Backup->new(
       db     => $db,
       clock  => $clock,
       config =>
           HBClient::Config->new( backup_interval => 0, backup_operations => 0 )
    );
my $time_only =
    HBClient::Scheduler::Backup->new(
                                      db     => $db,
                                      clock  => $clock,
                                      config =>
                                          HBClient::Config->new(
                                                        backup_interval => '1h',
                                                        backup_operations => 0
                                          ) );
my $activity_only =
    HBClient::Scheduler::Backup->new(
       db     => $db,
       clock  => $clock,
       config =>
           HBClient::Config->new( backup_interval => 0, backup_operations => 3 )
    );
ok !$activity_only->due, 'disabled time trigger ignores idle age';
ok $time_only->due,      'time alone can trigger';
ok !defined $activity_only->status->{deadline_epoch},
    'disabled deadline is undefined';
ok !defined $time_only->status->{operations_remaining},
    'disabled activity threshold has no countdown';

$now = $epoch + 60;
my $dbh = $db->{dbh};
$dbh->do( 'CREATE TABLE data(ih TEXT PRIMARY KEY,n INTEGER)' );
my %callbacks = (
  validate => \&HBClient::Torrent::Identity::validate,
  write    => sub ( $ih, $record ) {
    $dbh->do( 'INSERT OR REPLACE INTO data VALUES(?,?)',
              undef, $ih, $record->{n} );
    return {ih => $ih};
  },
  read => sub ( $identities ) {
    my $keys = [ map { $identities->{$_}{ih} } sort keys %$identities ];
    my $list = join ',', ( '?' ) x @$keys;
    return
        $dbh->selectall_hashref( "SELECT * FROM data WHERE ih IN ($list)",
                                 'ih', undef, @$keys );
  } );
my @keys = map { sprintf( '%040x', $_ ) } 1 .. 5;
$db->verified_batch( {$keys[0] => {n => 1}, $keys[1] => {n => 2}}, %callbacks );
is $scheduler->status->{operations_remaining}, 1,
    'two verified datasets counted';
$db->verified_batch( {$keys[0] => {n => 5}}, %callbacks,
                     count_operations => 0 );
ok !$scheduler->due, 'routine statistics do not trigger';
$db->transaction(
  sub {
    $db->savepoint(
                   sub { $dbh->do( 'UPDATE data SET n=6' ); return {ok => 1}; },
                   operations => 2 );
    is $scheduler->status->{disposition}, 'DEFERRED',
        'ignore uncommitted activity';
    ok !$scheduler->due, 'no action inside transaction';
    return {ok => 0};
  } );
is $scheduler->status->{operations_remaining}, 1,
    'rollback never advances scheduling';
$db->verified_batch( {$keys[2] => {n => 3}}, %callbacks );
is_deeply $scheduler->status->{reasons}, ['operations'],
    'activity triggers before deadline';
ok $activity_only->due, 'activity trigger independent';
ok !$time_only->due,    'disabled operations ignored';
$db->verified_batch( {$keys[3] => {n => 4}, $keys[4] => {n => 5}}, %callbacks );
is $scheduler->status->{operations_remaining}, 0, 'overshoot clamped to zero';
ok $scheduler->due, 'overshooting threshold still qualifies';
$now = $epoch + 3600;
my $both = $scheduler->status;
is_deeply $both->{reasons}, [qw(interval operations)],
    'one decision records both causes';
is $both->{due}, 1, 'one outstanding backup';
is $disabled->status->{disposition}, 'DISABLED',
    'both disabled even if overdue and active';
ok !$disabled->due, 'no periodic triggers enabled';
$db->close;
$db->initialize;
is_deeply $scheduler->status->{reasons}, $both->{reasons},
    'both reasons survive clean restart';
$available = 0;
eval { $db->backup };
like $@, qr/Not enough space/, 'actual backup failed';
is_deeply $scheduler->status->{reasons}, $both->{reasons},
    'failed attempt does not reset schedule';
$available = 100000000;
$db->backup;
my $reset = $db->backup_state;
$now = $reset->{last_backup_epoch};
isnt $reset->{last_backup_id}, $baseline->{last_backup_id},
    'real backup published';
is $scheduler->status->{seconds_remaining},    3600, 'success resets time';
is $scheduler->status->{operations_remaining}, 3,    'success resets activity';
ok !$scheduler->due, 'both causes cleared';

my $reader = HBClient::DB::Core->new( root => $root );
$reader->initialize( read_only => 1 );
$now += 3600;
my $observer =
    HBClient::Scheduler::Backup->new( db => $reader, clock => $clock );
is $observer->status->{blocked_by}, 'read_only',
    'independent reader cannot schedule writes';
ok !$observer->due, 'read-only never requests execution';
$reader->close;
my $other = DBI->connect( "dbi:SQLite:dbname=$root/hbclient.db",
                          '', '', {RaiseError => 1} );
$other->do( 'DELETE FROM data' );
$other->disconnect;
eval { $db->check_external_changes };
like $@, qr/External database modification/, 'external edit detected';
is $scheduler->status->{disposition}, 'SUSPENDED', 'review blocks decisions';
ok !$scheduler->due, 'incident overrides overdue interval';
$db->close;
my $default_db = HBClient::DB::Core->new( root => tempdir( CLEANUP => 1 ) );
$default_db->db_create;
$default_db->backup;
my $start = $default_db->backup_state->{last_backup_epoch};
my $defaults =
    HBClient::Scheduler::Backup->new( db => $default_db, clock => $clock );
$now = $start + 86399;
ok !$defaults->due, 'default interval waits until a full day has elapsed';
++$now;
is_deeply $defaults->status->{reasons}, ['interval'],
    'default 24-hour trigger on an idle profile';
$now = $start + 60;
$default_db->transaction(
  sub {
    $default_db->{dbh}->do(
'CREATE TABLE numbered AS WITH RECURSIVE sequence(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM sequence WHERE n<9999) SELECT n FROM sequence'
    );
    return {ok => 1};
  },
  operations => 9999 );
ok !$defaults->due, '9,999 operations below default';
$default_db->transaction(
  sub {
    $default_db->{dbh}->do( 'INSERT INTO numbered VALUES(10000)' );
    return {ok => 1};
  },
  operations => 1 );
is_deeply $defaults->status->{reasons}, ['operations'],
    'default threshold reached before interval';
my $live = HBClient::Scheduler::Backup->new( db => $default_db );
ok $live->due, 'default system clock works with real committed activity';
$default_db->close;
done_testing;
