use v5.40;
use common::sense;
use feature qw(signatures);
use Test::More;
use File::Temp qw(tempdir);
use HBClient::DB::Core;

local $ENV{HOME} = tempdir( CLEANUP => 1 );

my $capacity = 100000000;
my $reserve  = 3000000;
for my $operation ( qw(optimize vacuum) ) {
  subtest $operation => sub {
    my $root      = tempdir( CLEANUP => 1 );
    my $available = $capacity;
    my $drop      = 0;
    my $db = HBClient::DB::Core->new(
      root            => $root,
      reserve_percent => 3,
      space_probe     => sub ( $path ) {
        if ( $drop && --$drop == 0 ) { return ( $capacity, $reserve - 1 ); }
        return ( $capacity, $available );
      } );
    my $initial = $db->initialize( create => 1 );
    my $dbh     = $db->{dbh};
    $db->transaction(
      sub {
        $dbh->do(
'CREATE TABLE items(hbid INTEGER PRIMARY KEY, name TEXT, payload BLOB)'
        );
        $dbh->do( 'CREATE INDEX by_name ON items(name)' );
        $dbh->do(
q{INSERT INTO items VALUES(42,'retained',zeroblob(100)),(57,'discard',zeroblob(524288))}
        );
        $dbh->do( 'DELETE FROM items WHERE hbid=57' );
        return {ok => 1};
      } );
    my $backup = $db->backup;
    my $status = $db->database_status;
    is $status->{database_id}, $initial->{database_id}, 'database identity';
    is $status->{quick_check}, 'ok',                    'quick check';
    ok $status->{writer_owned}, 'this process owns writer';
    is $status->{external_changes},       'unchanged', 'external baseline';
    is $status->{backup}{count},          1,           'backup status';
    is $status->{storage}{reserve_bytes}, $reserve,    'configured reserve';
    my $plan     = $db->maintenance_status;
    my $required = $plan->{$operation . '_bytes'};
    ok $required> 0, 'positive storage allowance';
    is $plan->{vacuum_bytes}, 2 * $plan->{current_bytes},
        'two logical database images';
    cmp_ok $plan->{reusable_bytes}, '>', 400000, 'deleted pages measured';
    ok scalar( grep {/items/} @{$plan->{optimize_candidates}} ),
        'preview identifies missing statistics';
    my $reader = HBClient::DB::Core->new( root => $root );
    $reader->initialize( read_only => 1 );
    ok !$reader->database_status->{writer_owned}, 'reader does not own writer';
    my $inspection = $reader->maintenance_status;
    is $inspection->{free_pages}, $plan->{free_pages}, 'reader can inspect';
    ok !defined $inspection->{optimize_candidates},
        'no optimize pragma on reader';
    eval { $reader->$operation() };
    like $@, qr/read-only/, 'read-only execution rejected';
    $reader->close;
    eval {
      $db->transaction( sub { $db->$operation(); return {ok => 1}; } );
    };
    like $@, qr/during a transaction/, 'cannot run inside transaction';

    $available = undef;
    is $db->maintenance_status->{$operation}{disposition}, 'UNKNOWN',
        'unknown status';
    is $db->database_status->{backup}{level}, 'unknown',
        'database remains inspectable';
    eval { $db->$operation() };
    like $@, qr/Cannot determine available space/, 'unknown blocks operation';
    $available = $reserve + $required - 1;
    is $db->maintenance_status->{$operation}{shortfall_bytes}, 1,
        'one byte short';
    eval { $db->$operation() };
    like $@, qr/Not enough space for database $operation.*1 B /,
        'reserve enforced';
    is $db->maintenance_status->{current_bytes}, $plan->{current_bytes},
        'no shrink or growth on refusal';
    is
        scalar $dbh->selectrow_array(
           q{SELECT count(*) FROM sqlite_schema WHERE name='sqlite_stat1'} ), 0,
        'no stats created by previews or refusals';

    if ( $operation eq 'optimize' ) {
      $available = $capacity;
      $drop      = 2;
      eval { $db->optimize };
      like $@, qr/Not enough space/, 'capacity dropped during optimize';
      is
          scalar $dbh->selectrow_array(
           q{SELECT count(*) FROM sqlite_schema WHERE name='sqlite_stat1'} ), 0,
          'statistics rolled back';
    }
    $available = $reserve + $required;
    ok $db->maintenance_status->{$operation}{allowed},
        'exact threshold permitted';
    my $result = $db->$operation();
    ok $result->{ok}, 'maintenance succeeded';
    is $result->{before_bytes}, $plan->{current_bytes}, 'original logical size';
    if ( $operation eq 'vacuum' ) {
      cmp_ok $result->{reclaimed_bytes}, '>', 400000, 'compacted';
      is $db->maintenance_status->{free_pages}, 0, 'free pages removed';
    } else {
      ok $dbh->selectrow_array(
                         q{SELECT stat FROM sqlite_stat1 WHERE idx='by_name'} ),
          'real index statistics created';
    }
    is_deeply $dbh->selectrow_arrayref(
       'SELECT hbid,name,length(payload) FROM items' ), [ 42, 'retained', 100 ],
        'retained row unchanged';
    is_deeply $db->verify, $initial, 'integrity and schema intact';
    ok $db->check_external_changes, 'own maintenance accepted';
    $available = $capacity;
    is_deeply $db->backup_status->{backups}, [$backup],
        'no snapshots retired or added';
    $db->close;
    is_deeply $db->initialize, $initial, 'clean checksum restart';
    my $other = DBI->connect( "dbi:SQLite:dbname=$root/hbclient.db",
                              '', '', {RaiseError => 1} );
    $other->do( "UPDATE items SET name='outside'" );
    $other->disconnect;
    eval { $db->$operation() };
    like $@, qr/External database modification/,
        'external changes stop maintenance';
    is $db->database_status->{external_changes}, 'review required',
        'incident visible';
    $db->close;
    eval { $db->$operation() };
    like $@, qr/Database closed/, 'closed database refused';
  };
}
subtest 'logical sizes include WAL pages' => sub {
  my $root    = tempdir( CLEANUP => 1 );
  my $db      = HBClient::DB::Core->new( root => $root );
  my $initial = $db->initialize( create => 1 );
  $db->close;

  # Prepare an existing WAL profile before the writer establishes its baseline.
  unlink "$root/hbclient.db.sha256" or die $!;
  my $fixture = DBI->connect( "dbi:SQLite:dbname=$root/hbclient.db",
                              '', '', {RaiseError => 1} );
  is scalar $fixture->selectrow_array( 'PRAGMA journal_mode=WAL' ), 'wal',
      'WAL enabled';
  $fixture->disconnect;
  $db->initialize;
  my $dbh = $db->{dbh};
  $dbh->do( 'PRAGMA wal_autocheckpoint=0' );
  $dbh->do( 'CREATE TABLE large(hbid INTEGER PRIMARY KEY, data BLOB)' );
  $dbh->do( 'INSERT INTO large VALUES(1,zeroblob(524288))' );
  $dbh->do( 'DELETE FROM large' );
  my $plan = $db->maintenance_status;
  cmp_ok $plan->{current_bytes}, '>', -s "$root/hbclient.db",
      'logical size exceeds checkpointed file';
  is $plan->{vacuum_bytes}, 2 * $plan->{current_bytes},
      'budget includes uncheckpointed growth';
  ok $db->optimize->{ok}, 'optimize under WAL';
  cmp_ok $db->vacuum->{reclaimed_bytes}, '>', 400000,
      'logical compaction under WAL';
  $db->close;
  is_deeply $db->initialize, $initial, 'WAL checkpoint and checksum restart';
  $db->close;
};
done_testing;
