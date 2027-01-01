use v5.40;
use common::sense;
use feature qw(signatures);
use Test::More;
use File::Temp qw(tempdir);
use File::Copy qw(copy);
use POSIX      ();
use HBClient::DB::Core;

local $ENV{HOME} = tempdir( CLEANUP => 1 );

my $root   = tempdir( CLEANUP => 1 );
my $path   = "$root/hbclient.db";
my $sum    = "$path.sha256";
my $db     = HBClient::DB::Core->new( root => $root );
my $status = $db->initialize( create => 1 );
$db->transaction(
  sub {
    $db->{dbh}->do( 'CREATE TABLE changes(id INTEGER)' );
    return {ok => 1};
  } );
ok $db->check_external_changes, 'own commit accepted';
$db->close;
open my $input,    '<:raw', $path or die $!;
open my $checksum, '<',     $sum  or die $!;
is scalar <$checksum>,
    Digest::SHA->new( 256 )->addfile( $input )->hexdigest . "\n",
    'published digest matches closed profile';
close $input;
close $checksum;
my $reader = HBClient::DB::Core->new( root => $root );
is_deeply $reader->initialize( read_only => 1 ), $status, 'reader allowed';
$reader->close;
ok -f $sum, 'reader preserves marker';
is_deeply $db->initialize, $status, 'clean restart';
ok !-e $sum, 'writer consumed checksum';
$db->close;

my $pid = fork;
die $! unless defined $pid;
unless ( $pid ) {
  $db->initialize;
  $db->transaction(
    sub {
      $db->{dbh}->do( 'INSERT INTO changes VALUES (1)' );
      return {ok => 1};
    } );
  POSIX::_exit( 23 );
}
waitpid $pid, 0;
is $? >> 8, 23, 'child exited without closing';
ok !-e $sum, 'no stale digest';
my @checks;
{
  no warnings 'redefine';
  my $validate = HBClient::DB::Core->can( '_validate' );
  local *HBClient::DB::Core::_validate = sub ( $self, $handle, $full = 0 ) {
    push @checks, $full;
    return $validate->( $self, $handle, $full );
  };
  is_deeply $db->initialize, $status, 'unclean restart';
}
ok $checks[0], 'full integrity check before recovery';
is scalar $db->{dbh}->selectrow_array( 'SELECT count(*) FROM changes' ), 1,
    'committed row survived';
$db->close;
my $outside =
    DBI->connect( "dbi:SQLite:dbname=$path", '', '', {RaiseError => 1} );
$outside->do( 'INSERT INTO changes VALUES (2)' );
$outside->disconnect;
eval { $db->initialize };
like $@, qr/checksum mismatch/, 'offline commit rejected';
ok -f $sum, 'original evidence preserved';
$reader->initialize( read_only => 1 );
is scalar $reader->{dbh}->selectrow_array( 'SELECT count(*) FROM changes' ), 2,
    'inspection remains possible';
$reader->close;

for my $action ( qw(poll transaction backup close replace) ) {
  my $profile = tempdir( CLEANUP => 1 );
  my $file    = "$profile/hbclient.db";
  my $engine  = HBClient::DB::Core->new( root => $profile );
  $engine->initialize( create => 1 );
  my $external =
      DBI->connect( "dbi:SQLite:dbname=$file", '', '', {RaiseError => 1} );
  $external->do( 'BEGIN' );
  $external->do( 'CREATE TABLE discarded(i)' );
  $external->do( 'ROLLBACK' );
  ok $engine->check_external_changes, 'external rollback harmless';

  if ( $action eq 'replace' ) {
    $external->disconnect;
    copy( $file, "$file.copy" ) or die $!;
    rename "$file.copy", $file or die $!;
  } else {
    $external->do( 'CREATE TABLE changed(i)' );
    $external->disconnect;
  }
  my $ran = 0;
  eval {
    if ( $action eq 'transaction' ) {
      $engine->transaction( sub { $ran++; return {ok => 1}; } );
    } elsif ( $action eq 'backup' ) {
      $engine->backup;
    } elsif ( $action eq 'close' ) {
      $engine->close;
    } else {
      $engine->check_external_changes;
    }
  };
  like $@, qr/External database modification/, "$action detects change";
  is $ran, 0, 'callback never ran';
  unless ( $action eq 'close' ) {
    eval { $engine->backup };
    like $@, qr/review/, 'backup blocked';
    $engine->close;
  }
  ok !-e "$file.sha256" && -f "$file.review", 'no new trusted digest';
  eval { $engine->initialize };
  like $@, qr/requires review/, 'no automatic reset';
  open my $log, '<', "$profile/logs/errors.log" or die $!;
  my @incidents = grep {/external_database_modification/} <$log>;
  ok @incidents, 'persistent incident log';
}

my $wal    = tempdir( CLEANUP => 1 );
my $engine = HBClient::DB::Core->new( root => $wal );
$engine->initialize( create => 1 );
$engine->close;

# Prepare a legacy WAL profile before HBClient takes ownership.
unlink "$wal/hbclient.db.sha256" or die $!;
my $fixture = DBI->connect( "dbi:SQLite:dbname=$wal/hbclient.db",
                            '', '', {RaiseError => 1} );
is scalar $fixture->selectrow_array( 'PRAGMA journal_mode=WAL' ), 'wal',
    'WAL fixture';
$fixture->disconnect;
$engine->initialize;
$engine->transaction(
     sub { $engine->{dbh}->do( 'CREATE TABLE wal_data(i)' ); return {ok => 1}; }
);
$engine->close;
ok -s "$wal/hbclient.db.sha256" && !-s "$wal/hbclient.db-wal",
    'WAL checkpointed';
$engine->initialize;
my $snapshot = DBI->connect( "dbi:SQLite:dbname=$wal/hbclient.db",
                             '', '', {RaiseError => 1} );
$snapshot->do( 'BEGIN' );
$snapshot->selectrow_array( 'SELECT count(*) FROM wal_data' );
$engine->{dbh}->sqlite_busy_timeout( 20 );
$engine->transaction(
  sub {
    $engine->{dbh}->do( 'INSERT INTO wal_data VALUES(1)' );
    return {ok => 1};
  } );
eval { $engine->close };
like $@, qr/checkpoint incomplete/,
    'outstanding reader prevents a clean checkpoint';
ok !-e "$wal/hbclient.db.sha256",
    'blocked checkpoint leaves no misleading checksum';
$snapshot->do( 'ROLLBACK' );
$snapshot->disconnect;
$engine->initialize;
is scalar $engine->{dbh}->selectrow_array( 'SELECT count(*) FROM wal_data' ),
    1, 'WAL commit recovered';
$engine->close;
open my $bad, '>', "$wal/hbclient.db.sha256" or die $!;
print $bad "bogus\n";
close $bad;
eval { $engine->initialize };
like $@, qr/invalid database checksum/, 'malformed checksum rejected';
done_testing;
