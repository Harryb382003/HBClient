use v5.40;
use common::sense;
use feature qw(signatures);
use Test::More;
use File::Temp qw(tempdir);
use HBClient::DB::Core;

local $ENV{HOME} = tempdir( CLEANUP => 1 );

my $root = tempdir( CLEANUP => 1 );
my $db   = HBClient::DB::Core->new( root => $root );
eval {
  $db->transaction( sub { return {ok => 1} } );
};
like $@, qr/Database closed/, 'closed connection rejected';
$db->initialize( create => 1 );

# Test-only tables and direct handle access stand in for future DB methods.
my $dbh = $db->{dbh};
$dbh->do( 'CREATE TABLE items(id INTEGER PRIMARY KEY)' );
$dbh->do(
'CREATE TABLE child(parent INTEGER REFERENCES items(id) DEFERRABLE INITIALLY DEFERRED)'
);
my $observer = DBI->connect( "dbi:SQLite:dbname=$root/hbclient.db",
                             '', '', {RaiseError => 1, PrintError => 0} );

sub committed () {
  return $observer->selectcol_arrayref( 'SELECT id FROM items ORDER BY id' );
}
ok !$db->in_transaction, 'idle';
eval {
  $db->savepoint( sub { die "unreachable" } );
};
like $@, qr/requires an active transaction/, 'no implicit outer transaction';
my $result = $db->transaction(
  sub {
    ok $db->in_transaction, 'active';
    $db->savepoint(
      sub {
        $dbh->do( 'INSERT INTO items VALUES(1)' );
        return {ok => 1};
      } );
    is_deeply committed(), [], 'release of first savepoint is not a commit';
    my $rejection = $db->transaction(
      sub {
        $dbh->do( 'INSERT INTO items VALUES(2)' );
        $db->savepoint(
          sub {
            $dbh->do( 'INSERT INTO items VALUES(3)' );
            return {ok => 1};
          } );
        return {ok => 0, reason => 'reject group'};
      } );
    is $rejection->{reason}, 'reject group', 'nested rejection returned';
    $db->savepoint(
      sub {
        $dbh->do( 'INSERT INTO items VALUES(4)' );
        $db->savepoint(
          sub {
            $dbh->do( 'INSERT INTO items VALUES(5)' );
            return {ok => 0};
          } );
        return {ok => 1};
      } );
    return {ok => 1, stored => 2};
  } );
is $result->{stored}, 2, 'callback data returned';
is_deeply committed(), [ 1, 4 ], 'only accepted rows committed';
$result = $db->transaction(
  sub {
    $dbh->do( 'INSERT INTO items VALUES(6)' );
    return {ok => 0};
  } );
is $result->{ok}, 0, 'outer rejection returned';
is_deeply committed(), [ 1, 4 ], 'outer rejection rolled back';

for my $case (
              qw(exception malformed sql_failure close backup deferred_commit) )
{
  eval {
    $db->transaction(
      sub {
        $db->savepoint(
          sub {
            $dbh->do( 'INSERT INTO items VALUES(7)' );
            return {ok => 1};
          } );
        if ( $case eq 'exception' ) { die "unexpected exception\n"; }
        if ( $case eq 'malformed' ) { return {}; }
        if ( $case eq 'sql_failure' ) {
          eval {
            $db->savepoint(
              sub {
                $dbh->do( 'INSERT INTO items VALUES(1)' );
                return {ok => 1};
              } );
          };
        }
        if ( $case eq 'close' )  { $db->close; }
        if ( $case eq 'backup' ) { $db->backup; }
        if ( $case eq 'deferred_commit' ) {
          $dbh->do( 'INSERT INTO child VALUES(999)' );
        }
        return {ok => 1};
      } );
  };
  my $failure = $@;
  ok length( $failure ), "$case raises";
  like $failure, qr/FOREIGN KEY/, 'real commit failure'
      if $case eq 'deferred_commit';
  like $failure, qr/UNIQUE/, 'caught inner failure still aborts outer work'
      if $case eq 'sql_failure';
  ok !$db->in_transaction, "$case ends scope";
  is_deeply committed(), [ 1, 4 ], "$case discarded released work";
}
is $dbh->selectrow_array( 'SELECT count(*) FROM child' ), 0,
    'no pending deferred violation';
{
  no warnings 'redefine';
  my $execute = DBI::db->can( 'do' );
  local *DBI::db::do = sub ( $handle, $sql, @params ) {
    if ( $sql =~ /^ROLLBACK TO/ ) { die "savepoint rollback failed\n"; }
    return $execute->( $handle, $sql, @params );
  };
  eval {
    $db->transaction(
      sub {
        $dbh->do( 'INSERT INTO items VALUES(8)' );
        return $db->savepoint( sub { return {ok => 0} } );
      } );
  };
  like $@, qr/savepoint rollback failed/, 'savepoint failure propagated';
  is_deeply committed(), [ 1, 4 ], 'outer rollback after savepoint failure';
}
$dbh->sqlite_busy_timeout( 20 );
$observer->do( 'BEGIN IMMEDIATE' );
eval {
  $db->transaction(
         sub { $dbh->do( 'INSERT INTO items VALUES(9)' ); return {ok => 1}; } );
};
like $@, qr/locked/, 'second writer times out';
$observer->do( 'ROLLBACK' );
$db->transaction(
        sub { $dbh->do( 'INSERT INTO items VALUES(10)' ); return {ok => 1}; } );
is_deeply committed(), [ 1, 4, 10 ], 'usable after errors';
{
  no warnings 'redefine';
  my $rollback = DBI::db->can( 'rollback' );
  local *DBI::db::rollback =
      sub { $rollback->( $_[0] ); die "secondary failure\n"; };
  eval {
    $db->transaction( sub { die "primary failure\n"; } );
  };
  like $@, qr/primary failure/, 'rollback preserves original exception';
  eval { $db->verify };
  like $@, qr/Database closed/, 'failed rollback quarantines connection';
}
$db->initialize;
ok $db->verify, 'explicit reopen works';
$db->close;
$observer->disconnect;
done_testing;
