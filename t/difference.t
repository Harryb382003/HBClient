use v5.40;
use common::sense;

use File::Temp qw(tempdir);
use Test::More;
use feature qw(signatures);

use HBClient::DB::Core;
use HBClient::Torrent::Identity ();

local $ENV{HOME} = tempdir( CLEANUP => 1 );

my @cases = (
              [
                'matching text', {name => 'File A'}, {name => 'File A'}, undef
              ],
              [
                'different text',
                {name => 'File A'},
                {name => 'File B'},
                'name: value differs'
              ],
              [ 'matching number', {size => 100},   {size => 100}, undef ],
              [ 'missing number',  {size => 100},   {}, 'size: missing' ],
              [ 'matching nulls',  {size => undef}, {size => undef}, undef ],
              [ 'missing null',    {size => undef}, {}, 'size: missing' ],
              [
                'zero instead of null',
                {size => undef},
                {size => 0},
                'size: value differs'
              ],
              [ 'matching zeroes', {size => 0}, {size => 0}, undef ],
              [
                'null instead of zero',
                {size => 0},
                {size => undef},
                'size: value differs'
              ],
              [ 'unrequested fields', {}, {extra => [ 0, undef ]}, undef ],
              [
                'additional fields',
                {name => 'File A', size => 100},
                {name => 'File A', size => 100, hbid => 1234}, undef
              ], );

for my $case ( @cases ) {
  my ( $label, $expected, $actual, $error ) = @$case;
  is HBClient::DB::Core::_difference( $expected, $actual, 'record' ),
      defined $error ? "record.$error" : undef, $label;
  is HBClient::DB::Core::_difference(
                                      {metadata => {file => $expected}},
                                      {
                                       hbid     => 1,
                                       metadata =>
                                           {tracker => 'A', file => $actual}
                                      },
                                      'record'
      ),
      defined $error ? "record.metadata.file.$error" : undef, "nested $label";
}
is HBClient::DB::Core::_difference( [ {size => 0} ],
                                    [ {size => 0, name => 'extra'} ], 'files' ),
    undef, 'hash inside array';
like HBClient::DB::Core::_difference( [0], [ 0, 1 ], 'files' ), qr/expected 1/,
    'array length remains exact';

# Read the complete row after updating only the submitted column.
my $root = tempdir( CLEANUP => 1 );
my $db   = HBClient::DB::Core->new( root => $root );
$db->initialize( create => 1 );
my $dbh = $db->{dbh};
my $ih  = 'a' x 40;
$dbh->do( 'CREATE TABLE items (ih TEXT PRIMARY KEY, name TEXT, size INTEGER)' );
$dbh->do( 'INSERT INTO items VALUES (?, ?, ?)', undef, $ih, 'original', 100 );
my $result = $db->verified_batch(
  {$ih => {name => 'File A'}},
  validate => \&HBClient::Torrent::Identity::validate,
  write    => sub ( $key, $fields ) {
    $dbh->do( 'UPDATE items SET name=? WHERE ih=?',
              undef, $fields->{name}, $key );
    return {ih => $key};
  },
  read => sub ( $identities ) {
    my $keys = [ map { $identities->{$_}{ih} } sort keys %$identities ];
    return
        $dbh->selectall_hashref( 'SELECT * FROM items WHERE ih=?',
                                 'ih', undef, @$keys );
  } );
is $result->{attempts}, 1, 'extra columns never cause a retry';
is_deeply $result->{committed}, [$ih], 'partial update commits';
is_deeply $dbh->selectrow_arrayref( 'SELECT name,size FROM items' ),
    [ 'File A', 100 ], 'unsubmitted value preserved';
$db->close;
done_testing;
