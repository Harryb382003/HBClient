use v5.40;
use common::sense;

use File::Copy qw(copy);
use File::Temp qw(tempdir);
use Test::More;

use HBClient::DB::Core;

local $ENV{HOME} = tempdir( CLEANUP => 1 );

my $root   = tempdir( CLEANUP => 1 );
my $legacy = tempdir( CLEANUP => 1 );
for my $file ( glob 'share/migrations/000[1-6]_*.sql' ) {
  copy( $file, $legacy ) or die $!;
}
my $old = HBClient::DB::Core->new( root => $root, migrations => $legacy );
is $old->initialize( create => 1 )->{schema_version}, 6, 'old schema';
my $ih     = 'a' x 40;
my $second = 'b' x 40;
$old->transaction(
  sub {
    $old->{dbh}->do(
       'INSERT INTO torrent_occurrences(ih,origin,discovered_on) VALUES(?,?,1)',
       undef, $ih, 'migration' );
    $old->{dbh}
        ->do( 'INSERT INTO torrents(ih,source,discovered_on) VALUES(?,?,1)',
              undef, $ih, 'tracker' );
    return {ok => 1};
  } );
$old->close;
my $db     = HBClient::DB::Core->new( root => $root );
my $status = $db->initialize;
is $status->{schema_version}, 14, 'migration';
my $occ = 'torrent_occurrences';
is_deeply $db->select( table => $occ, fields => [qw(hbid source)] ),
    [ {hbid => 1, source => 'migration'} ],
    'existing hbid and source preserved';
is_deeply $db->select( table => 'torrents', fields => ['source'] ),
    [ {source => 'tracker'} ], 'native source preserved';
my $name = q{O'Brien '); DROP TABLE torrents; --};
my $new = $db->transaction(
  sub {
    my $keys = $db->insert(
                         table   => $occ,
                         records => [
                           {ih => $second, discovered_on => 2},
                           {ih => $second, source => 'disk', discovered_on => 2}
                         ] );
    is_deeply $keys, [ {hbid => 2}, {hbid => 3} ],
        'generated keys in input order';
    is_deeply $db->insert(
               table   => 'torrents',
               records => [ {ih => $second, name => $name, discovered_on => 2} ]
        ),
        [ {ih => $second} ], 'text key';
    return {ok => 1};
  } );
is_deeply $db->select(
                       table  => 'torrents',
                       fields => ['name'],
                       where  => {name => $name}
    ),
    [ {name => $name} ], 'value binding';
is_deeply $db->select(
                       table  => $occ,
                       fields => ['hbid'],
                       where  => {source => undef}
    ),
    [ {hbid => 2} ], 'IS NULL';
is_deeply $db->select(
                       table  => $occ,
                       fields => ['hbid'],
                       where  => {ih => [ $ih, $second, $ih ], source => 'disk'}
    ),
    [ {hbid => 3} ], 'list and scalar predicates';
is_deeply $db->select( table => $occ, fields => ['hbid'], where => {ih => []} ),
    [], 'empty list';
is_deeply $db->select(
                       table  => $occ,
                       fields => ['source'],
                       where  => {hbid => [ reverse( 1 .. 45000 ), '01' ]}
    ),
    [ {source => 'migration'}, {source => undef}, {source => 'disk'} ],
    'large lists preserve order, projection and uniqueness';
my %file = (
             ih              => $ih,
             path            => 'file',
             filename        => 'file',
             length          => 1,
             path_components => "l4:filee",
             pieces_root     => "\0\xff" x 16,
             sha1            => "\xff\0" x 10,
             symlink_path    => "l1:\xffe" );
my @files = map {
  { %file, file_index => $_ }
} ( 2, 0, 1 );
is_deeply $db->insert( table => 'torrent_files', records => \@files ),
    [ map { {ih => $ih, file_index => $_} } ( 2, 0, 1 ) ], 'bulk composite ids';
is_deeply $db->select(
                       table  => 'torrent_files',
                       fields => [ keys %file, 'file_index' ],
                       where  => {ih => $ih}
    ),
    [ @files[ 1, 2, 0 ] ], 'binary round trip in manifest order';
is_deeply $db->select(
                   table  => 'torrent_files',
                   fields => ['file_index'],
                   where => {file_index => 0, pieces_root => $file{pieces_root}}
    ),
    [ {file_index => 0} ], 'blob predicate and zero';
is_deeply $db->update(
                       table => $occ,
                       set   => {size => 0, source => ''},
                       where => {hbid => 3}
    ),
    {hbid => 3}, 'update identity';
is_deeply $db->select(
                       table  => $occ,
                       fields => [qw(source size ih)],
                       where  => {hbid => 3}
    ),
    [ {source => '', size => 0, ih => $second} ], 'empty, zero and omitted';
$db->update(
             table => 'torrents',
             set   => {name => undef},
             where => {ih   => $second} );
is_deeply $db->select(
                       table  => 'torrents',
                       fields => ['name'],
                       where  => {ih => $second}
    ),
    [ {name => undef} ], 'explicit NULL';

for my $options (
                  {table => 'database_info', fields => ['database_id']},
                  {table => $occ,            fields => ['origin']},
                  {table => $occ,            fields => [ 'ih', 'ih' ]},
                  {table => $occ,            fields => ['*']},
                  {table => $occ, fields => ['ih'], where => {'1=1' => 1}},
                  {
                   table  => $occ,
                   fields => ['ih'],
                   where  => {path => [ {} ]}
                  },
                  {table => $occ, fields => ['ih'], raw => 'bad'},
                  {table => $occ, fields => []} )
{
  eval { $db->select( %$options ) };
  ok $@, 'invalid projection or predicate rejected';
}
for my $case (
               [ $occ, {}, {size => 1} ],
               [ $occ, {ih   => $ih}, {size     => 3} ],
               [ $occ, {hbid => 1},   {ih       => $second} ],
               [ $occ, {hbid => 1},   {hbid     => 9} ],
               [ $occ, {hbid => 1},   {'size=0' => 1} ],
               [ $occ, {hbid => 1},   {size     => -1} ],
               [ $occ, {hbid => 99},  {size     => 0} ],
               [ $occ, {hbid => 1}, {} ],
               [
                 'torrent_files', {ih => $ih, file_index => 0}, {length => 5}
               ] )
{
  eval {
    $db->update(
                 table => $case->[0],
                 where => $case->[1],
                 set   => $case->[2] );
  };
  ok $@, 'invalid or unsafe update rejected';
}
for my $row (
              {hbid   => 10},
              {keeper => 2},
              {ih     => 'c' x 40},
              {source => []},
              {origin => 'x'} )
{
  eval {
    $db->insert( table   => $occ,
                 records => [ {ih => $ih, discovered_on => 3, %$row} ] );
  };
  ok $@, 'invalid insert rejected';
}
my $bad =
    [ {%file, file_index => 3}, {%file, file_index => 4, sha1 => 'short'} ];
eval { $db->insert( table => 'torrent_files', records => $bad ) };
like $@, qr/constraint/i, 'second row fails';
eval {
  $db->transaction(
    sub {
      eval { $db->insert( table => 'torrent_files', records => $bad ) };
      return {ok => 1};
    } );
};
like $@, qr/constraint/i, 'caught failure cannot commit partial work';
is_deeply $db->select(
                       table  => 'torrent_files',
                       fields => ['ih'],
                       where  => {file_index => 3}
    ),
    [], 'no partial insert';

# Match the largest manifest encountered in the benchmark without touching
# a real torrent. Exercise composite key sorting across many query chunks.
my $large = $db->insert(
  table   => 'torrent_files',
  records => [
    map {
      {
       ih              => $second,
       file_index      => $_,
       path            => "$_",
       filename        => "$_",
       length          => 0,
       path_components => 'l' . length( $_ ) . ":" . $_ . 'e'}
    } 0 .. 20639
  ] );
is scalar @$large, 20640, 'oversized manifest inserted intact';
my $rows = $db->select(
               table  => 'torrent_files',
               fields => ['file_index'],
               where => {ih => $second, file_index => [ reverse( 0 .. 20639 ) ]}
);
is_deeply [ map { $_->{file_index} } @$rows ], [ 0 .. 20639 ],
    'numeric ordering across chunks';
my $reader = HBClient::DB::Core->new( root => $root );
$reader->initialize( read_only => 1 );
is scalar @{$reader->select( table => $occ, fields => ['ih'] )}, 3,
    'reader sees committed rows';
eval {
  $reader->update( table => $occ, where => {hbid => 1}, set => {size => 1} );
};
like $@, qr/read-only/, 'ownership guard';
$reader->close;
is_deeply $db->verify, $status, 'integrity preserved';
$db->close;
eval { $db->select( table => $occ, fields => ['ih'] ) };
like $@, qr/closed/, 'closed guard';
done_testing;
