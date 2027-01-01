use v5.40;
use common::sense;

use File::Temp qw(tempdir);
use Test::More;
use feature qw(signatures);

use HBClient::DB::Core;
use HBClient::Torrent::Identity ();

local $ENV{HOME} = tempdir( CLEANUP => 1 );

my $root = tempdir( CLEANUP => 1 );
my $db   = HBClient::DB::Core->new( root => $root );
$db->initialize( create => 1 );
my $dbh = $db->{dbh};
$dbh->do( 'CREATE TABLE sample(ih TEXT PRIMARY KEY, n INTEGER)' );
my @sizes;
my $bad = 0;
my %operations = (
  validate => \&HBClient::Torrent::Identity::validate,
  write    => sub ( $ih, $record ) {
    my $n = $record->{n};
    $dbh->do( 'INSERT OR REPLACE INTO sample VALUES(?,?)',
              undef, $ih, $n == $bad ? -1 : $n );
    return {ih => $ih};
  },
  read => sub ( $identities ) {
    my $keys = [ map { $identities->{$_}{ih} } sort keys %$identities ];
    push @sizes, scalar @$keys;
    my $list = join ',', ( '?' ) x @$keys;
    return
        $dbh->selectall_hashref( "SELECT * FROM sample WHERE ih IN ($list)",
                                 'ih', undef, @$keys );
  } );
for my $case ( [], [99], [100], [ 100, 1 ], [ 100, 100, 1 ] ) {
  my $count = 0;
  $count += $_ for @$case;
  my %input = map { sprintf( '%040x', $_ ) => {n => $_} } 1 .. $count;
  @sizes = ();
  my $result = $db->verified_batches( \%input, %operations );
  is_deeply \@sizes, $case, "$count records split correctly";
  is scalar @{$result->{committed}}, $count, "$count committed";
}
my %input = map { sprintf( '%040x', $_ ) => {n => $_} } 1 .. 101;
@sizes = ();
$db->verified_batch( \%input, %operations );
is_deeply \@sizes, [101], 'explicit batch remains atomic';
$db->close;
$db = HBClient::DB::Core->new( root => $root, sql_batch_size => 3 );
$db->initialize;
$dbh   = $db->{dbh};
%input = map { sprintf( '%040x', $_ ) => {n => $_} } 1 .. 7;
$bad   = 2;
@sizes = ();
my $result = $db->verified_batches( \%input, %operations );
is_deeply \@sizes, [ 3, 2, 3, 1 ], 'retry scoped to one batch';
is $result->{batches},                 3, 'three independent batches';
is $result->{attempts},                4, 'includes retry';
is scalar keys %{$result->{rejected}}, 1, 'one rejection';
is scalar @{$result->{committed}},     6, 'remaining records committed';
$dbh->do( 'DELETE FROM sample' );
my @keys   = map { sprintf( '%040x', $_ ) } 1 .. 7;
my $v2     = 'a' x 64;
my $broken = 'c' x 40;
my %mixed = (
              %input,
              $v2         => {n => 8},
              $broken     => [],
              'Z' x 40    => {},
              ''          => undef,
              " $keys[0]" => {n => 9} );
my %report;
$bad    = 0;
@sizes  = ();
$result = $db->verified_batches( \%mixed, %operations, report => \%report );
is_deeply \%report,           $result,     'published report matches return';
is_deeply \@sizes,            [ 3, 3, 2 ], 'only valid records consume slots';
is_deeply $report{committed}, [ @keys, $v2 ], 'both ih lengths accepted';
is_deeply $report{rejected},
    {
     $broken     => 'Expected a dataset hash',
     'Z' x 40    => 'Invalid ih',
     ''          => 'Invalid ih',
     " $keys[0]" => 'Invalid ih'
    },
    'invalid inputs retained exactly';
ok $report{ok}, 'partial success';
open my $log, '<', "$root/logs/errors.log" or die $!;
my @invalid = grep {/invalid_batch_record/} <$log>;
close $log;
is scalar @invalid, 4, 'one error per invalid record';
unlike join( '', @invalid ), qr/Z{40}/, 'malformed key excluded from logs';

is $dbh->selectrow_array( 'SELECT count(*) FROM sample' ), 8,
    'only valid rows persisted';
$dbh->do( 'DELETE FROM sample' );

# Batch 1 retries without record 2. Batch 2 rolls back 4 and fails on 5.
$bad = 2;
$dbh->do(
  q{CREATE TEMP TRIGGER break_batch BEFORE INSERT ON sample
 WHEN NEW.n=5 BEGIN SELECT RAISE(ABORT,'stop batch'); END} );
eval { $db->verified_batches( \%mixed, %operations, report => \%report ) };
like $@, qr/stop batch/, 'exception stops processing';
is $report{ok},       0, 'aborted run marked unsuccessful';
is $report{batches},  2, 'includes interrupted batch';
is $report{attempts}, 3, 'includes retry and failed attempt';
is_deeply $report{committed}, [ @keys[ 0, 2 ] ], 'earlier commits preserved';
is_deeply $report{failed},    [ @keys[ 3, 4 ] ], 'attempted rows rolled back';
is_deeply $report{unattempted}, [ @keys[ 5, 6 ], $v2 ],
    'rest of current and later batches untouched';
is_deeply $report{rejected},
    {%{$result->{rejected}}, $keys[1] => 'dataset.n: value differs'},
    'preflight and verification rejects preserved';
is_deeply $dbh->selectcol_arrayref( 'SELECT ih FROM sample ORDER BY ih' ),
    $report{committed}, 'report agrees with database';

# Real SQL failure during retry after the first pass tried all three.
$dbh->do( 'DELETE FROM sample' );
$dbh->do( 'DROP TRIGGER break_batch' );
@sizes = ();
my $retry_writer = sub ( $ih, $record ) {
  if ( @sizes ) { $dbh->do( 'INSERT INTO missing_table VALUES(1)' ); }
  return $operations{write}->( $ih, $record );
};
eval {
  $db->verified_batch(
                       {map { $_ => $input{$_} } @keys[ 0 .. 2 ]}, %operations,
                       write  => $retry_writer,
                       report => \%report );
};
like $@, qr/missing_table/, 'SQL error survives reporting';
is_deeply $report{failed}, [ @keys[ 0, 2 ] ],
    'failed retry counts attempts across both passes';
is_deeply $report{rejected}, {$keys[1] => 'dataset.n: value differs'},
    'first mismatch preserved';
is_deeply $report{committed}, [], 'no stale successes';
is $dbh->selectrow_array( 'SELECT count(*) FROM sample' ), 0,
    'failed retry left no rows';
$db->close;

for my $invalid ( 0, -1, 1.5, 'abc' ) {
  eval { HBClient::DB::Core->new( root => $root, sql_batch_size => $invalid ) };
  like $@, qr/positive integer/, "reject $invalid";
}
done_testing;
