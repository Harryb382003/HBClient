use v5.40;
use common::sense;

use File::Temp qw(tempdir);
use JSON::PP;
use Test::More;
use feature qw(signatures);

use HBClient::DB::Core;
use HBClient::Torrent::Identity ();

local $ENV{HOME} = tempdir( CLEANUP => 1 );

my $root = tempdir( CLEANUP => 1 );
my $db   = HBClient::DB::Core->new( root => $root );
$db->initialize( create => 1 );
my $dbh = $db->{dbh};
$dbh->do( 'CREATE TABLE items (ih TEXT PRIMARY KEY, name TEXT)' );
$dbh->do(
'CREATE TABLE files (ih TEXT REFERENCES items, idx INTEGER, bytes INTEGER, PRIMARY KEY(ih,idx))'
);
my ( $first, $second, $third ) = map { $_ x 40 } qw(a b c);
my %batch = map { $_ => {name => "new $_", files => [ 0, 42 ]} }
    ( $first, $second, $third );
my $mode = 'normal';
my @reads;
my $writer = sub ( $ih, $record ) {
  if ( $mode eq 'sql' ) { $dbh->do( 'INSERT INTO absent VALUES(1)' ) }
  if ( $mode eq 'missing' && $ih eq $third ) { return {ih => $ih} }
  if ( $mode eq 'all' || ( $mode eq 'second' && @reads ) ) {
    $record->{name} = 'wrong';
  }
  if ( ( $mode eq 'partial' || $mode eq 'second' ) && $ih eq $second ) {
    $record->{files}[1] = 999;
  }
  $dbh->do(
'INSERT INTO items VALUES(?,?) ON CONFLICT(ih) DO UPDATE SET name=excluded.name',
    undef, $ih, $record->{name} );
  $dbh->do( 'DELETE FROM files WHERE ih=?', undef, $ih );
  my $index = 0;
  for my $size ( @{$record->{files}} ) {
    $dbh->do( 'INSERT INTO files VALUES(?,?,?)', undef, $ih, $index++, $size );
  }
  return {ih => $ih};
};
my $fetch = sub ( $keys ) {
  push @reads, [@$keys];
  if ( $mode eq 'bad_read' ) { return undef }
  my $list = join ',', ( '?' ) x @$keys;
  my $rows = $dbh->selectall_arrayref(
"SELECT ih,name,idx,bytes FROM items LEFT JOIN files USING(ih) WHERE ih IN ($list)",
    undef, @$keys );
  my %actual;
  for my $row ( @$rows ) {
    my ( $ih, $name, $index, $size ) = @$row;
    $actual{$ih}{name} = $name;
    $actual{$ih}{files}[$index] = $size;
  }
  if ( $mode eq 'extra' ) { $actual{'d' x 40} = {} }
  return \%actual;
};
my $reader = sub ( $identities ) {
  return $fetch->( [ map { $identities->{$_}{ih} } sort keys %$identities ] );
};
my %operations = (
                   validate => \&HBClient::Torrent::Identity::validate,
                   write    => $writer,
                   read     => $reader );
my $result = $db->verified_batch(
                                  {
                                   $second =>
                                       {name => 'original', files => [87]}
                                  },
                                  %operations );
is $result->{attempts}, 1, 'clean insert';
is_deeply $result->{committed}, [$second], 'confirmed identity';
@reads  = ();
$mode   = 'partial';
$result = $db->verified_batch( \%batch, %operations );
is_deeply \@reads, [ [ $first, $second, $third ], [ $first, $third ] ],
    'single filtered retry';
is_deeply $result->{committed}, [ $first, $third ],
    'verified survivors committed';
like $result->{rejected}{$second}, qr/files\[1\]/, 'first mismatch located';
is $batch{$second}{files}[1], 42, 'writer cannot mutate baseline';
my $stored = $fetch->( [ $first, $second, $third ] );
is_deeply $stored->{$second}, {name => 'original', files => [87]},
    'whole old dataset preserved';
is_deeply $stored->{$first}, $batch{$first}, 'zero byte child retained';
open my $log, '<', "$root/DEV/errors.log" or die $!;
my $entry = decode_json( scalar <$log> );
is $entry->{context}{ih},      $second, 'diagnostics identify rejected ih';
is $entry->{context}{attempt}, 1,       'attempt recorded';
close $log;
$batch{$first}{name} = 'updated';

for my $case ( qw(second sql bad_read extra all) ) {
  @reads = ();
  $mode  = $case;
  my $response = eval { $db->verified_batch( \%batch, %operations ) };
  my $error    = $@;
  if ( $mode eq 'all' ) {
    is $response->{ok},                      0, 'all rejected';
    is scalar keys %{$response->{rejected}}, 3, 'all discrepancies';
    is scalar @reads,                        1, 'no empty retry';
  } else {
    ok length $error, "$case throws";
    is scalar @reads, ( $case eq 'second' ? 2 : $case eq 'sql' ? 0 : 1 ),
        "$case bounded attempts";
  }
  $mode = 'normal';
  is_deeply $fetch->( [ $first, $second, $third ] ), $stored,
      "$case no changes";
}
$dbh->do( 'DELETE FROM files WHERE ih=?', undef, $third );
$dbh->do( 'DELETE FROM items WHERE ih=?', undef, $third );
$mode   = 'missing';
$result = $db->verified_batch( \%batch, %operations );
is $result->{rejected}{$third}, 'missing dataset', 'omission detected';
is_deeply $fetch->( [ $first, $second ] ),
    {$first => $batch{$first}, $second => $batch{$second}}, 'updates committed';
my $invalid = $db->verified_batch( {uc( $first ) => {}}, %operations );
is_deeply $invalid->{rejected}, {uc( $first ) => 'Invalid ih'},
    'no normalization';
is $invalid->{attempts}, 0, 'invalid input starts no transaction';
is $invalid->{ok},       0, 'all invalid is unsuccessful';
eval {
  $db->transaction( sub { $db->verified_batch( \%batch, %operations ) } );
};
like $@, qr/own transaction/, 'reject nesting';
is $db->verified_batch( {}, %operations )->{attempts}, 0, 'empty input';
$db->close;

# A second connection commits after the mismatch is logged but before retry.
my $other = DBI->connect( "dbi:SQLite:dbname=$root/hbclient.db",
                          '', '', {RaiseError => 1} );
my $errors = HBClient::Errors->new(
  root     => $root,
  handlers => {
    verification_mismatch => sub {
      $other->do( "UPDATE items SET name='newer' WHERE ih=?", undef, $first );
      return {};
    }
  } );
$db = HBClient::DB::Core->new( root => $root, errors => $errors );
$db->initialize;
$dbh  = $db->{dbh};
$mode = 'partial';
eval { $db->verified_batch( \%batch, %operations ) };
like $@, qr/External database modification/, 'concurrent change stops retry';
is $fetch->( [$first] )->{$first}{name}, 'newer', 'external commit preserved';
$db->close;
eval { $db->initialize };
like $@, qr/requires review/, 'retry incident survives restart';

# Acknowledge the inspected test edit before testing fresh writes.
unlink "$root/hbclient.db.review" or die $!;
$other->sqlite_busy_timeout( 20 );
$other->{PrintError} = 0;
$mode = 'normal';
$db->initialize;
$dbh = $db->{dbh};
my $locked_reader = sub ( $identities ) {
  my $keys = [ map { $identities->{$_}{ih} } sort keys %$identities ];
  eval {
    $other->do( "UPDATE items SET name='interference' WHERE ih=?",
                undef, $first );
  };
  like $@, qr/locked/, 'other writer excluded until verification completes';
  is $other->selectrow_array( "SELECT name FROM items WHERE ih=?",
                              undef, $first ),
      'newer', 'reader sees only committed state';
  return $fetch->( $keys );
};
$db->verified_batch(
                     {$first => $batch{$first}},
                     validate => \&HBClient::Torrent::Identity::validate,
                     write    => $writer,
                     read     => $locked_reader );
is $other->selectrow_array( "SELECT name FROM items WHERE ih=?",
                            undef, $first ),
    'updated', 'new value visible after commit';
ok $other->do( "UPDATE items SET name='after' WHERE ih=?", undef, $first ),
    'writer lock released after commit';
eval { $db->close };
like $@, qr/External database modification/, 'shutdown catches later change';
$other->disconnect;
done_testing;
