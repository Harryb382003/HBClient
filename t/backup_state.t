use v5.40;
use common::sense;

use File::Copy qw(copy);
use File::Temp qw(tempdir);
use JSON::PP   qw(decode_json);
use POSIX      ();
use Test::More;
use feature qw(signatures);

use HBClient::DB::Core;
use HBClient::Torrent::Identity ();

local $ENV{HOME} = tempdir( CLEANUP => 1 );

my $root      = tempdir( CLEANUP => 1 );
my $available = 100000000;
my $db = HBClient::DB::Core->new(
                         root           => $root,
                         sql_batch_size => 3,
                         early_rotation => 0,
                         space_probe => sub { return ( 100000000, $available ) }
);
eval { $db->backup_state };
like $@, qr/Database closed/, 'state requires an open connection';
my $identity = $db->db_create;
is $identity->{schema_version}, 20, 'scheduling migration installed';
my $initial = {
               operation_count         => 0,
               last_backup_operations  => 0,
               last_backup_epoch       => undef,
               last_backup_id          => undef,
               operations_since_backup => 0};
is_deeply $db->backup_state, $initial, 'new profile has no scheduling history';
my $dbh = $db->{dbh};
$dbh->do( 'CREATE TABLE sample(ih TEXT PRIMARY KEY,n INTEGER)' );
$dbh->do( 'CREATE TABLE parent(id INTEGER PRIMARY KEY)' );
$dbh->do(
'CREATE TABLE child(id INTEGER REFERENCES parent(id) DEFERRABLE INITIALLY DEFERRED)'
);
my $reader = HBClient::DB::Core->new( root => $root );
$reader->initialize( read_only => 1 );
$db->transaction(
  sub {
    $dbh->do( 'INSERT INTO parent VALUES(1)' );
    $db->savepoint(
      sub {
        $dbh->do( 'INSERT INTO parent VALUES(2)' );
        return {ok => 1};
      },
      operations => 1 );
    is $reader->backup_state->{operation_count}, 0,
        'released savepoint is not a commit';
    $db->transaction(
      sub {
        $db->savepoint(
          sub { $dbh->do( 'INSERT INTO parent VALUES(3)' ); return {ok => 1}; },
          operations => 1 );
        return {ok => 0};
      },
      operations => 2 );
    return {ok => 1};
  },
  operations => 1 );
is $reader->backup_state->{operation_count}, 2,
    'only committed parent and child scopes count';
is_deeply $dbh->selectcol_arrayref( 'SELECT id FROM parent ORDER BY id' ),
    [ 1, 2 ], 'nested rollback also undoes data';
$reader->close;
$db->transaction(
  sub {
    $db->savepoint(
          sub { $dbh->do( 'INSERT INTO parent VALUES(3)' ); return {ok => 1}; },
          operations => 1 );
    return {ok => 0};
  },
  operations => 1 );
is $db->backup_state->{operation_count}, 2,
    'outer rejection undoes nested operations';
eval {
  $db->transaction(
         sub { $dbh->do( 'INSERT INTO child VALUES(999)' ); return {ok => 1}; },
         operations => 8 );
};
like $@, qr/FOREIGN KEY/i, 'constraint fails at commit';
is $db->backup_state->{operation_count}, 2,
    'failed commit also rolls back accounting';
eval {
  $db->transaction(
    sub {
      $dbh->do( 'INSERT INTO parent VALUES(4)' );
      die "writer exception\n";
    },
    operations => 1 );
};
like $@, qr/writer exception/, 'exception propagated';
is $db->backup_state->{operation_count}, 2, 'exception contributes nothing';
eval {
  $db->transaction(
          sub { $dbh->do( 'INSERT INTO parent VALUES(5)' ); return {ok => 1}; },
          operations => -1 );
};
like $@, qr/nonnegative integer/, 'invalid operation count refused';
is $dbh->selectrow_array( 'SELECT count(*) FROM parent' ), 2,
    'accounting errors atomic with work';
$db->transaction(
         sub { $dbh->do( 'INSERT INTO child VALUES(1)' ); return {ok => 1}; } );
is $db->backup_state->{operation_count}, 2, 'bookkeeping defaults to zero';

my @keys     = map { sprintf( '%040x', $_ ) } 1 .. 7;
my %batch    = map { $keys[$_] => {n => $_ + 1} } 0 .. 6;
my $mismatch = 2;
my $fail     = 5;
my %ops = (
  validate => \&HBClient::Torrent::Identity::validate,
  write    => sub ( $ih, $record ) {
    my $n = $record->{n};
    if ( $n == $fail ) { die "stop batch\n"; }
    $dbh->do( 'INSERT OR REPLACE INTO sample VALUES(?,?)',
              undef, $ih, $n == $mismatch ? -1 : $n );
    return {ih => $ih};
  },
  read => sub ( $identities ) {
    my $keys = [ map { $identities->{$_}{ih} } sort keys %$identities ];
    my $list = join ',', ( '?' ) x @$keys;
    return
        $dbh->selectall_hashref( "SELECT * FROM sample WHERE ih IN ($list)",
                                 'ih', undef, @$keys );
  } );
my %report;
eval {
  $db->verified_batches( {%batch, 'invalid' => {}}, %ops, report => \%report );
};
like $@, qr/stop batch/, 'second batch failed';
is_deeply $report{committed}, [ @keys[ 0, 2 ] ],
    'first batch kept two verified survivors';
is $db->backup_state->{operation_count}, 4,
    'retries, rejections and failed batch excluded';
$fail = $mismatch = 0;
$db->verified_batches( \%batch, %ops, count_operations => 0 );
is $db->backup_state->{operation_count}, 4, 'routine statistics opt out';
$db->verified_batch( \%batch, %ops );
is $db->backup_state->{operation_count}, 11,
    'redundant successful datasets counted once';
my $before = $db->backup_state;
$available = 0;
eval { $db->backup };
like $@, qr/Not enough space/, 'failed backup';
is_deeply $db->backup_state, $before, 'no baseline for failure';
$available = 100000000;
my $snapshot = $db->backup;
open my $file, '<', "$snapshot.json" or die $!;
my $meta = decode_json( scalar <$file> );
close $file;
my $baseline = {
                operation_count         => 11,
                last_backup_operations  => 11,
                last_backup_id          => $meta->{backup_id},
                last_backup_epoch       => $meta->{created},
                operations_since_backup => 0};
is_deeply $db->backup_state, $baseline,
    'baseline matches the published manifest';
$db->close;
$db = HBClient::DB::Core->new( root => $root );
is_deeply $db->initialize,   $identity, 'clean restart';
is_deeply $db->backup_state, $baseline, 'restart retained baseline';
$db->close;
my $restored = HBClient::DB::Core->new( root => tempdir( CLEANUP => 1 ) );
$restored->db_restore( $snapshot );
is_deeply $restored->backup_state, $baseline,
    'restored state reflects selected snapshot';
$restored->close;

# Terminate after one commit and during another without running close.
my $pid = fork;
unless ( defined $pid ) { die "fork failed: $!"; }
unless ( $pid ) {
  my $child = HBClient::DB::Core->new( root => $root );
  $child->initialize;
  $child->transaction(
    sub {
      $child->{dbh}->do( 'INSERT INTO parent VALUES(6)' );
      return {ok => 1};
    },
    operations => 1 );
  $child->transaction(
    sub {
      $child->savepoint(
        sub {
          $child->{dbh}->do( 'INSERT INTO parent VALUES(7)' );
          return {ok => 1};
        },
        operations => 1 );
      POSIX::_exit( 47 );
    } );
  POSIX::_exit( 48 );
}
waitpid( $pid, 0 );
is $?, 47 << 8, 'abrupt exit with open transaction';
$db->initialize;
my $recovered =
    {%$baseline, operation_count => 12, operations_since_backup => 1};
is_deeply $db->backup_state, $recovered,
    'only durable work advances counter across crash';
is_deeply $db->{dbh}->selectcol_arrayref( 'SELECT id FROM parent ORDER BY id' ),
    [ 1, 2, 6 ], 'counter matches recovered records';
{
  no warnings 'redefine';
  local *DBI::db::sqlite_backup_to_file = sub { die "failed snapshot\n"; };
  eval { $db->backup };
  like $@, qr/failed snapshot/, 'copy failure propagated';
}
is_deeply $db->backup_state, $recovered,
    'failure preserves previous backup ID, epoch and outstanding operations';
$db->close;
$db->initialize;
is_deeply $db->backup_state, $recovered,
    'outstanding operations survive another restart';
$db->backup;
my $next = $db->backup_state;
isnt $next->{last_backup_id}, $baseline->{last_backup_id},
    'successful retry advances ID';
is $next->{operation_count},        12, 'backup bookkeeping adds no operations';
is $next->{last_backup_operations}, 12, 'new baseline';
is $next->{operations_since_backup}, 0, 'new interval has zero operations';
$db->close;

# The filesystem and SQLite cannot share one atomic commit. Simulate an
# accounting failure after publication and ensure no older pair is retired.
$db->initialize;
$db->transaction(
    sub { $db->{dbh}->do( 'INSERT INTO parent VALUES(8)' ); return {ok => 1}; },
    operations => 1 );
my $pending = $db->backup_state;
$db->{dbh}->do(
q{CREATE TEMP TRIGGER refuse_baseline BEFORE UPDATE OF last_backup_id ON backup_state BEGIN SELECT RAISE(ABORT,'cannot record baseline'); END}
);
eval { $db->backup };
like $@, qr/cannot record baseline/,
    'post-publication accounting failure surfaced';
is_deeply $db->backup_state, $pending, 'previous baseline remains due';
is $db->backup_status->{count}, 3, 'verified pair remains available';
$db->close;
$db->initialize;
is_deeply $db->backup_state, $pending,
    'failure did not reset pending work on restart';
$db->backup;
is $db->backup_state->{operations_since_backup}, 0, 'retry clears pending work';
my $idle_id = $db->backup_state->{last_backup_id};
$db->backup;
isnt $db->backup_state->{last_backup_id}, $idle_id,
    'idle backup advances scheduling baseline';
is $db->backup_state->{operation_count}, 13,
    'idle backup still has zero operation cost';
$db->close;
my $v1 = tempdir( CLEANUP => 1 );
copy( 'share/migrations/0001_database.sql', $v1 ) or die $!;
my $profile = tempdir( CLEANUP => 1 );
my $legacy  = HBClient::DB::Core->new( root => $profile, migrations => $v1 );
my $old     = $legacy->db_create;
$legacy->close;
my $upgrade = HBClient::DB::Core->new( root => $profile );
is $upgrade->initialize->{database_id}, $old->{database_id},
    'v1 upgrade retains identity';
my ( $safety ) = glob "$profile/backups/*.db.json";
open my $safety_file, '<', $safety or die $!;
my $safety_metadata = decode_json( scalar <$safety_file> );
close $safety_file;
is $upgrade->backup_state->{last_backup_id}, $safety_metadata->{backup_id},
    'pre-migration backup recorded';
is $upgrade->backup_state->{operation_count}, 0, 'no invented history';
$upgrade->close;
done_testing;
