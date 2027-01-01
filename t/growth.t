use v5.40;
use common::sense;

use File::Copy qw(copy);
use File::Temp qw(tempdir);
use Test::More;
use feature qw(signatures);

use HBClient::DB::Core;
use HBClient::Torrent::Identity ();

local $ENV{HOME} = tempdir( CLEANUP => 1 );

my $capacity   = 100000000;
my $reserve    = 2000000;
my $migrations = tempdir( CLEANUP => 1 );
copy( 'share/migrations/0001_database.sql',           $migrations ) or die $!;
copy( 'share/migrations/0002_backup_state.sql',       $migrations ) or die $!;
copy( 'share/migrations/0003_backup_retry.sql',       $migrations ) or die $!;
copy( 'share/migrations/0004_backup_events.sql',      $migrations ) or die $!;
copy( 'share/migrations/0005_backup_retention.sql',   $migrations ) or die $!;
copy( "share/migrations/0006_torrents.sql",           $migrations ) or die $!;
copy( 'share/migrations/0007_occurrence_source.sql',  $migrations ) or die $!;
copy( 'share/migrations/0008_occurrence_stat.sql',    $migrations ) or die $!;
copy( 'share/migrations/0012_announce_inventory.sql', $migrations ) or die $!;
copy( 'share/migrations/0011_plaintext_credentials.sql', $migrations )
    or die $!;
copy( 'share/migrations/0010_trackers.sql', $migrations ) or die $!;
copy( 'share/migrations/0009_volumes.sql',  $migrations ) or die $!;
open my $sql, '>', "$migrations/0013_growth.sql" or die $!;
print $sql 'CREATE TABLE expanded AS SELECT zeroblob(1048576) AS data;';
close $sql;

for my $case (
             qw(sufficient short unknown after_backup before_commit oversized) )
{
  subtest "migration $case" => sub {
    my $root     = tempdir( CLEANUP => 1 );
    my $original = HBClient::DB::Core->new( root => $root );
    my $initial  = $original->initialize( create => 1 );
    $original->close;
    my $bytes  = -s "$root/hbclient.db";
    my $probes = 0;
    my $retry  = 0;
    my $db = HBClient::DB::Core->new(
      root        => $root,
      migrations  => $migrations,
      space_probe => sub ( $target ) {
        if ( $target ne $root || $retry ) { return ( $capacity, $capacity ); }
        ++$probes;
        if ( $case eq 'unknown' ) { return (); }
        if ( $case eq 'short' ) {
          return ( $capacity, $reserve + 3 * $bytes - 1 );
        }
        if ( $case eq 'after_backup' && $probes == 2 ) {
          return ( $capacity, $reserve + 2 * $bytes - 1 );
        }
        if ( $case eq 'before_commit' && $probes == 3 ) {
          return ( $capacity, $reserve - 1 );
        }
        if ( $case eq 'oversized' ) {
          return ( $capacity, $reserve + 3 * $bytes );
        }
        return ( $capacity, $capacity );
      } );
    my $status  = eval { $db->initialize };
    my $failure = $@;
    if ( $case eq 'sufficient' ) {
      is $failure, '', 'upgrade allowed';
    } else {
      like $failure, qr/space for database migration/, 'migration stopped';
      my @snapshots = glob "$root/backups/*.db";
      my $early     = $case eq 'short' || $case eq 'unknown';
      is scalar @snapshots, ( $early ? 0 : 1 ),
          'only a started upgrade retained its backup';
      is $probes, ( $early ? 1 : $case eq 'after_backup' ? 2 : 3 ),
          'stopped at correct gate';
      is_deeply $original->initialize( read_only => 1 ), $initial,
          'migration history unchanged';
      is
          scalar $original->{dbh}->selectrow_array(
                "SELECT count(*) FROM sqlite_master WHERE name='expanded'" ), 0,
          'no partial table';
      $original->close;
      $retry  = 1;
      $status = $db->initialize;
    }
    is $status->{schema_version}, 13, 'upgrade committed';
    is
        scalar $db->{dbh}
        ->selectrow_array( 'SELECT length(data) FROM expanded' ), 1048576,
        'new data intact';
    $db->close;
  };
}

my $root = tempdir( CLEANUP => 1 );
subtest 'restoring an older schema' => sub {
  my $old      = HBClient::DB::Core->new( root => tempdir( CLEANUP => 1 ) );
  my $status   = $old->initialize( create => 1 );
  my $snapshot = $old->backup;
  $old->close;
  my $available = $reserve + ( -s $snapshot );
  my $target    = tempdir( CLEANUP => 1 );
  my $restore = HBClient::DB::Core->new(
                        root        => $target,
                        migrations  => $migrations,
                        space_probe => sub { return ( $capacity, $available ); }
  );
  eval { $restore->initialize( restore => $snapshot ) };
  like $@, qr/space for database migration/,
      'room to restore but no room to upgrade';
  ok !-e "$target/hbclient.db", 'unupgraded stage not published';
  $available = $capacity;
  my $updated = $restore->initialize( restore => $snapshot );
  is $updated->{database_id}, $status->{database_id},
      'restored original database';
  is $updated->{schema_version}, 13,
      'staged upgrade succeeds after space returns';
  ok !-e "$target/backups", 'no redundant copy during restore';
  $restore->close;
};
my ( $mode, $probes, $writes ) = ( 'normal', 0, 0 );
my $required;
my $db = HBClient::DB::Core->new(
  root           => $root,
  sql_batch_size => 2,
  space_probe    => sub ( $target ) {
    ++$probes;
    if ( $mode eq 'retry' && $writes ) { return ( $capacity, $reserve ); }
    if ( $mode eq 'unknown' )          { die "no capacity\n"; }
    if ( $mode eq 'short' ) { return ( $capacity, $reserve + $required - 1 ); }
    if ( $mode eq 'boundary' ) { return ( $capacity, $reserve + $required ); }
    if ( $mode eq 'later' ) {
      return ( $capacity, $reserve + ( $probes <= 2 ? $required : 0 ) );
    }
    if ( $mode eq 'rollback' && $writes >= 3 ) {
      return ( $capacity, $reserve - 1 );
    }
    if ( $mode eq 'large' ) { return ( $capacity, $reserve + 4 * $required ); }
    return ( $capacity, $capacity );
  } );
$db->initialize( create => 1 );
my $dbh = $db->{dbh};
$dbh->do( 'CREATE TABLE items(ih TEXT PRIMARY KEY, n INTEGER)' );
$dbh->do( 'CREATE TABLE extra(data BLOB)' );
my ( $page_size ) = $dbh->selectrow_array( 'PRAGMA page_size' );
$required = 6 * $page_size;
my @ih = map { sprintf( '%040x', $_ ) } 1 .. 24;
my %operations = (
  validate => \&HBClient::Torrent::Identity::validate,
  write    => sub ( $key, $row ) {
    ++$writes;
    $dbh->do( 'INSERT INTO items VALUES(?,?)', undef, $key, $row->{n} );
    if ( $mode eq 'large' ) {
      $dbh->do( 'INSERT INTO extra VALUES(zeroblob(1048576))' );
    }
    return {ih => $key};
  },
  read => sub ( $identities ) {
    my $keys = [ map { $identities->{$_}{ih} } sort keys %$identities ];
    my $list = join ',', ( '?' ) x @$keys;
    return
        $dbh->selectall_hashref( "SELECT * FROM items WHERE ih IN ($list)",
                                 'ih', undef, @$keys );
  } );
for my $case ( qw(normal boundary short unknown later rollback large) ) {
  subtest "bulk import $case" => sub {
    $mode   = $case;
    $probes = $writes = 0;
    $dbh->do( 'DELETE FROM items' );
    my $count = $case eq 'normal' ? 24 : 4;
    my %batch = map { $ih[$_] => {n => $_} } 0 .. $count - 1;
    my %report;
    eval { $db->verified_batches( \%batch, %operations, report => \%report ) };
    my $failure = $@;

    if ( $case eq 'normal' || $case eq 'boundary' ) {
      is $failure,                     '',     'import allowed';
      is scalar @{$report{committed}}, $count, 'all rows committed';
      if ( $case eq 'normal' ) {
        cmp_ok $probes, '>=', 3,  'long run rechecks periodically';
        cmp_ok $probes, '<',  12, 'ample headroom avoids probing every batch';
      }
    } else {
      like $failure, qr/space for database bulk import/,
          'unsafe import stopped';
      ok !$report{ok}, 'caller sees failure';
      if ( $case eq 'later' || $case eq 'rollback' ) {
        is_deeply $report{committed}, [ @ih[ 0, 1 ] ], 'earlier batch retained';
        if ( $case eq 'later' ) {
          is_deeply $report{unattempted}, [ @ih[ 2, 3 ] ],
              'remaining rows untouched';
          is $writes, 2, 'second batch never started';
        } else {
          is_deeply $report{failed}, [ @ih[ 2, 3 ] ],
              'current transaction rolled back';
        }
      } elsif ( $case eq 'large' ) {
        is_deeply $report{failed}, [ @ih[ 0, 1 ] ],
            'unexpected expansion blocked';
        is scalar $dbh->selectrow_array( 'SELECT count(*) FROM extra' ), 0,
            'child rows rolled back';
      } else {
        is $writes, 0, 'no callbacks';
        is_deeply $report{unattempted}, [ @ih[ 0 .. 3 ] ], 'all unattempted';
      }
    }
    is_deeply $dbh->selectcol_arrayref( 'SELECT ih FROM items ORDER BY ih' ),
        $report{committed}, 'report agrees with SQLite';
    ok !$db->in_transaction, 'no open transaction';
  };
}
$mode   = 'retry';
$writes = 0;
$dbh->do( 'DELETE FROM items' );
my %report;
my $mismatch = sub ( $key, $row ) {
  if ( $key eq $ih[0] ) { $row->{n} = 999; }
  return $operations{write}->( $key, $row );
};
eval {
  $db->verified_batch(
                       {$ih[0] => {n => 0}, $ih[1] => {n => 1}}, %operations,
                       write  => $mismatch,
                       report => \%report );
};
like $@, qr/space for database bulk import/, 'no headroom to retry';
is $report{attempts}, 1, 'blocked retry not counted as a started transaction';
is_deeply $report{failed}, [ $ih[1] ],
    'survivor attempted once before rollback';
ok exists $report{rejected}{$ih[0]}, 'confirmed mismatch remains rejected';
is $writes, 2, 'no writes repeated';
is scalar $dbh->selectrow_array( 'SELECT count(*) FROM items' ), 0,
    'first pass rolled back';
$mode = 'normal';
$db->close;
done_testing;
