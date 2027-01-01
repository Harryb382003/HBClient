use v5.40;
use common::sense;

use File::Copy qw(copy);
use File::Temp qw(tempdir);
use Test::More;
use feature qw(signatures);

use HBClient::DB::Core;
use HBClient::Torrent::Identity ();

local $ENV{HOME} = tempdir( CLEANUP => 1 );

my $root   = tempdir( CLEANUP => 1 );
my $legacy = tempdir( CLEANUP => 1 );
for my $migration ( glob 'share/migrations/000[1-5]_*.sql' ) {
  copy( $migration, $legacy ) or die $!;
}
my $old      = HBClient::DB::Core->new( root => $root, migrations => $legacy );
my $original = $old->initialize( create => 1 );
is $original->{schema_version}, 5, 'existing profile';
$old->close;
my $db      = HBClient::DB::Core->new( root => $root );
my $profile = $db->initialize;
is $profile->{database_id}, $original->{database_id},
    'upgrade preserves identity';
is $profile->{schema_version}, 9, 'torrent schema installed';
my $dbh = $db->{dbh};
my ( $first, $hybrid, $alias, $pure, $missing ) =
    ( 'a' x 40, 'b' x 40, 'c' x 64, 'd' x 64, 'e' x 40 );
my $indexes = $dbh->selectcol_arrayref(
q{SELECT name FROM sqlite_schema WHERE type='index' AND tbl_name IN ('torrents','torrent_occurrences','torrent_files') AND sql IS NOT NULL ORDER BY name}
);
is_deeply $indexes,
    [
  sort
      qw(idx_torrents_v2 idx_torrents_name idx_torrents_dimensions idx_torrents_pieces idx_occurrences_ih idx_occurrences_md5 idx_occurrences_location idx_occurrences_keeper idx_files_length idx_files_path idx_files_filename_length)
    ], 'all explicit indexes installed';
my $occurrence =
    'INSERT INTO torrent_occurrences(ih,discovered_on) VALUES (?,1)';
my $identity =
'INSERT INTO torrents(ih,ih_v2,meta_version,discovered_on) VALUES (?,?,?,1)';
my $add = sub ( $ih, $second = undef, $version = undef ) {
  $db->transaction(
    sub {
      $dbh->do( $occurrence, undef, $ih );
      $dbh->do( $identity, undef, $ih, $second, $version );
      return {ok => 1};
    } );
};
$add->( $first );
$add->( $hybrid, $alias, 2 );
$add->( $pure,   undef,  2 );
is $dbh->selectrow_array( 'SELECT count(*) FROM torrents' ), 3,
    'partial v1, hybrid and pure v2';
for my $bad ( 'A' x 40, 'f' x 39, 'g' x 40, 'a' x 40 . "\0junk",
              'a' x 40 . "\n" )
{
  eval { $add->( $bad ) };
  like $@, qr/CHECK constraint/i, 'reject malformed ih';
}
for my $bad ( [$alias],
              [ $missing, $pure,    2 ],
              [ $missing, $alias,   2 ],
              [ $missing, 'F' x 64, 2 ],
              [ $missing, 'a' x 64, undef ] )
{
  eval { $add->( @$bad ) };
  like $@, qr/constraint|conflicting/i,
      'reject conflicting or malformed hybrid';
}
is $dbh->selectrow_array( 'SELECT count(*) FROM torrent_occurrences' ), 3,
    'failed inserts rolled back';
eval {
  $db->transaction(
           sub { $dbh->do( $occurrence, undef, $missing ); return {ok => 1} } );
};
like $@, qr/foreign key/i, 'orphan fails at commit';
$dbh->do(
"INSERT INTO volumes(volume_uuid,name,discovered_on,last_seen) VALUES('V','Test',1,1)"
);
$dbh->do(
"UPDATE torrent_occurrences SET keeper=1,volume_uuid='V',path='dir/a',md5=? WHERE ih=?",
  undef, 'a' x 32, $first );
$dbh->do( $occurrence, undef, $first );
my $extra = $dbh->sqlite_last_insert_rowid;
$dbh->do( "UPDATE torrent_occurrences SET md5=? WHERE hbid=?",
          undef, 'a' x 32, $extra );
$dbh->do(
"UPDATE torrents SET length=0,total_length=0,piece_length=16384,private=0,pieces_fingerprint=? WHERE ih=?",
  undef, 'b' x 32, $first );
my $file =
q{INSERT INTO torrent_files(ih,file_index,path,filename,path_components,length) VALUES (?,0,'dir/a','a',x'6c333a646972313a6165',0)};
$dbh->do( $file, undef, $first );
$dbh->do( $file, undef, $pure );
$dbh->do(
'UPDATE torrent_files SET length=1,pieces_root=zeroblob(32),sha1=zeroblob(20) WHERE ih=?',
  undef, $pure );
my @invalid = (
   [ $identity,                                    $missing, undef, undef ],
   [ $file,                                        $first ],
   [ $file,                                        $missing ],
   [ "UPDATE torrents SET ih=? WHERE ih=?",        $missing, $first ],
   [ "UPDATE torrents SET ih_v2=? WHERE ih=?",     $pure,    $hybrid ],
   [ "DELETE FROM torrents WHERE ih=?",            $first ],
   [ "DELETE FROM torrent_occurrences WHERE ih=?", $pure ],
   [ "UPDATE torrent_occurrences SET ih=? WHERE hbid=?",     $pure, $extra ],
   [ "UPDATE torrent_occurrences SET keeper=1 WHERE hbid=?", $extra ],
   [
     "UPDATE torrent_occurrences SET volume_uuid='V',path='dir/a' WHERE hbid=?",
     $extra
   ], );

for my $field ( qw(length total_length piece_count file_count) ) {
  push @invalid, ["UPDATE torrents SET $field=-1"];
}
for my $assignment (
                     'private=2',      'piece_length=0',
                     'meta_version=1', "pieces_fingerprint='bad'",
                     "length='invalid'" )
{
  push @invalid, ["UPDATE torrents SET $assignment"];
}
for my $assignment ( 'size=-1', 'keeper=2', "path='../a'", "md5='bad'" ) {
  push @invalid, ["UPDATE torrent_occurrences SET $assignment"];
}
for my $assignment (
                     'length=-1',                'file_index=-1',
                     "filename='b'",             'sha1=zeroblob(19)',
                     'pieces_root=zeroblob(31)', "path_components='text'" )
{
  push @invalid, ["UPDATE torrent_files SET $assignment"];
}
for my $case ( @invalid ) {
  my ( $sql, @values ) = @$case;
  eval { $dbh->do( $sql, undef, @values ) };
  like $@, qr/constraint|immutable|missing first|last occurrence|cannot store/i,
      $sql;
}
$dbh->do( 'DELETE FROM torrent_occurrences WHERE hbid=?', undef, $extra );
$dbh->do( $occurrence,                                    undef, $first );
cmp_ok $dbh->sqlite_last_insert_rowid, '>', $extra,
    'retired occurrence id not recycled';
my $result = $db->verified_batch(
                            {$first => {ih_v2 => 'A' x 64}},
                            validate => \&HBClient::Torrent::Identity::validate,
                            write    => sub { die 'unexpected write' },
                            read     => sub { die 'unexpected read' } );
like $result->{rejected}{$first}, qr/Invalid hybrid/,
    'Perl rejects bad alias before SQL';
is_deeply $db->verify, $profile, 'integrity after rejected records';
$db->close;
done_testing;
