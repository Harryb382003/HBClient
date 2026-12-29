use v5.40;
use common::sense;
use feature qw(signatures);
use Test::More;
use File::Temp qw(tempdir);
use HBClient::DB;

my $root = tempdir( CLEANUP => 1 );
my $db   = HBClient::DB->new( root => $root );
$db->initialize( create => 1 );
my $dbh = $db->{dbh};
$dbh->do( 'CREATE TABLE sample(ih TEXT PRIMARY KEY, n INTEGER)' );
my @sizes;
my $bad  = 0;
my $stop = 0;
my %operations = (
  write => sub ( $ih, $record ) {
    my $n = $record->{n};
    if ( $n == $stop ) { die "stop batch\n"; }
    $dbh->do( 'INSERT OR REPLACE INTO sample VALUES(?,?)',
              undef, $ih, $n == $bad ? -1 : $n );
    return 1;
  },
  read => sub ( $keys ) {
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
$db = HBClient::DB->new( root => $root, sql_batch_size => 3 );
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
eval { $db->verified_batches( {%input, z => {}}, %operations ) };
like $@, qr/Invalid ih/, 'bad final key caught before first commit';
is $dbh->selectrow_array( 'SELECT count(*) FROM sample' ), 0, 'no writes';
$bad  = 0;
$stop = 5;
eval { $db->verified_batches( \%input, %operations ) };
like $@, qr/stop batch/, 'exception stops processing';
is $dbh->selectrow_array( 'SELECT count(*) FROM sample' ), 3,
    'only first batch committed';
$db->close;

for my $invalid ( 0, -1, 1.5, 'abc' ) {
  eval { HBClient::DB->new( root => $root, sql_batch_size => $invalid ) };
  like $@, qr/positive integer/, "reject $invalid";
}
done_testing;
