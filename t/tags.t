use v5.40;
use common::sense;

use File::Copy qw(copy);
use File::Temp qw(tempdir);
use Test::More;
use Time::HiRes ();
use feature     qw(signatures);

use HBClient::DB::Core;
use HBClient::Errors;
use HBClient::Injector::Local;
use HBClient::Tags;

local $ENV{HOME} = tempdir( CLEANUP => 1 );
my $root = tempdir( CLEANUP => 1 );
my $old  = tempdir( CLEANUP => 1 );
for my $file ( glob 'share/migrations/*.sql' ) {
  unless ( $file =~ /(?:001[7-9]|0020)_/ ) { copy( $file, $old ) or die $!; }
}
my $legacy = HBClient::DB::Core->new( root => $root, migrations => $old );
$legacy->db_create;
my $past = 'a' x 40;
$legacy->transaction(
  sub {
    $legacy->insert( table   => 'torrent_occurrences',
                     records => [ {ih => $past, discovered_on => 1} ] );
    $legacy->insert( table   => 'torrents',
                     records => [ {ih => $past, discovered_on => 1} ] );
    return {ok => 1};
  } );
$legacy->close;
copy( 'share/migrations/0017_tags.sql', $old ) or die $!;
my $v17 = HBClient::DB::Core->new( root => $root, migrations => $old );
$v17->initialize;
$v17->{dbh}->do( 'UPDATE torrent_occurrences SET tag_inspected_on=123' );
$v17->close;
my $db = HBClient::DB::Core->new( root => $root );
is $db->initialize->{schema_version}, 20, 'upgrade populated version 17';
my $h = $db->{dbh};
is $h->selectrow_array( 'SELECT tag_inspected_on FROM torrent_occurrences' ),
    undef, 'legacy tag state unknown';
my $library = HBClient::Tags->new( $db );
my $injector =
    HBClient::Injector::Local->new(
                                db     => $db,
                                errors => HBClient::Errors->new( root => $root )
    );
my $uuid = 'TAGTEST';
$db->insert(
             table   => 'volumes',
             records => [
                          {
                           volume_uuid   => $uuid,
                           name          => 'test',
                           discovered_on => 1,
                           last_seen     => 1}
             ] );
my $scan = {files => {}};
my $add  = sub ( $file, $name, @tags ) {
  my $path = "$root/$file.torrent";
  open my $fh, '>:raw', $path or die $!;
  print $fh "d4:infod4:name1:"
      . $name
      . "e8:metadatad7:taglistl"
      . join(
             '',
             map { ref $_ eq 'SCALAR' ? 'i' . $$_ . 'e' : length( $_ ) . ":$_" }
                  @tags
      ) . 'eee';
  close $fh;
  my @s = Time::HiRes::lstat( $path );
  $scan->{files}{$path} = {
                           path        => "$file.torrent",
                           volume_uuid => $uuid,
                           permission  => 'readonly',
                           inode       => $s[1],
                           device      => $s[0],
                           size        => $s[7],
                           mtime       => sprintf( '%.0f', $s[9] * 1000000 ),
                           ctime       => sprintf( '%.0f', $s[10] * 1000000 )};
};
my $run = sub ( $force = 0 ) {
  my $result = $injector->compare( $scan, inspect_known => $force );
  return $injector->retain( $result );
};
my $active = sub ( $ih ) {
  return [
           sort map { $_->{tag} }
               @{
             $db->select(
                          table  => 'active_torrent_tags',
                          fields => ['tag'],
                          where  => {ih => $ih} )} ];
};
my $id = sub ( $name ) {
  return $h->selectrow_array( 'SELECT tag_id FROM tags WHERE tag=?', undef,
                              $name );
};
my $invalid = sub ( $code, $label ) {
  eval { $code->() };
  ok $@, $label;
};
my $personal = $library->create( 'Favorite' );
is $h->selectrow_array( 'SELECT exportable FROM tags WHERE tag_id=?',
                        undef, $personal ),
    0, 'private default';
$library->set_exportable( $personal, 1 );
is $h->selectrow_array( 'SELECT exportable FROM tags WHERE tag_id=?',
                        undef, $personal ),
    1, 'explicit export';
$library->set_exportable( $personal, 0 );
$add->( 'A', 'x', 'Alpha', 'Alpha', 'alpha', 'Favorite', 'bad' . "\0", '  ' );
$add->( 'B', 'x', 'Alpha', 'A.lpha' );
is $run->(), 2, 'two representations acquired';
my ( $ih ) = $h->selectrow_array(
                  "SELECT ih FROM torrent_occurrences WHERE path='A.torrent'" );
is_deeply $active->( $ih ), [qw(A.lpha Alpha Favorite alpha)],
    'union exact spelling, reject malformed siblings';
is $run->(), 0, 'warm scan skips inspection';
my $alpha = $id->( 'Alpha' );
is_deeply $h->selectrow_arrayref(
                            'SELECT source,exportable FROM tags WHERE tag_id=?',
                            undef, $alpha ),
    [ 'IMPORTED', 1 ], 'import defaults';
is_deeply $h->selectrow_arrayref(
'SELECT t.source,t.exportable,a.source FROM tags t JOIN torrent_tags a USING(tag_id) WHERE tag_id=?',
  undef,
  $personal
    ),
    [ 'USER', 0, 'IMPORTED' ], 'independent provenance';
$library->assign( $past, $alpha );
$library->remove( $ih, $alpha );
$run->( 1 );
is_deeply $active->( $past ), ['Alpha'], 'other ih unaffected';
is_deeply $active->( $ih ), [qw(A.lpha Favorite alpha)],
    'individual decision survives rescan';
$library->set_suppressed( $alpha, 1 );
is_deeply $active->( $past ), [], 'global suppression hides active usage';
$invalid->( sub { $library->assign( $ih, $alpha ) },
            'no assignment while suppressed' );
$add->( 'C', 'y', 'Alpha' );
$run->();
my ( $other ) = $h->selectrow_array(
                  "SELECT ih FROM torrent_occurrences WHERE path='C.torrent'" );
is_deeply $active->( $other ), [], 'global suppression prevents new usage';
$library->set_suppressed( $alpha, 0 );
is_deeply $active->( $past ), ['Alpha'], 'restore original usage';
is_deeply $active->( $ih ), [qw(A.lpha Favorite alpha)],
    'individual decision wins';
$library->assign( $ih, $alpha );
$library->rename( $alpha, 'Beta' );
is $id->( 'Beta' ), $alpha, 'rename preserves identity';
my $alias = $id->( 'Alpha' );
$run->( 1 );
is_deeply $active->( $other ), ['Beta'], 'reacquisition follows rename';
$library->remove( $ih, $personal );
$db->merge_tags( $alpha, $personal );
$run->( 1 );
is_deeply $active->( $other ), ['Favorite'],
    'old spelling redirects after merge';
is_deeply $active->( $ih ), [qw(A.lpha alpha)],
    'suppression wins merge collision';
is $h->selectrow_array( 'SELECT count(*) FROM tags WHERE replacement_tag_id=?',
                        undef, $personal ),
    2, 'redirects flattened';
$invalid->( sub { $db->merge_tags( $personal, $personal ) }, 'self merge' );
$invalid->( sub { $library->rename( $personal, 'alpha' ) },
            'duplicate rename rollback' );

for my $bad (
              {tag                => ''},
              {tag                => "\t "},
              {tag                => "x\0y"},
              {tag                => 'alpha'},
              {status             => 'BAD'},
              {source             => 'BAD'},
              {exportable         =>  2},
              {modified_on        =>  0},
              {discovered_on      => -1},
              {status             => 'REDIRECTED'},
              {replacement_tag_id => $personal},
              {status => 'REDIRECTED', replacement_tag_id => $alias},
              {status => 'REDIRECTED', replacement_tag_id => 99999} )
{
  $invalid->(
    sub {
      $db->insert( table   => 'tags',
                   records => [ {tag => 'invalid', discovered_on => 1, %$bad} ]
      );
    },
    'invalid library record' );
}
for my $bad (
              {tag_id      => $alias},
              {tag_id      => 99999},
              {ih          => 'b' x 40},
              {status      => 'BAD'},
              {source      => 'BAD'},
              {assigned_on => -1},
              {modified_on => 0} )
{
  $invalid->(
    sub {
      $db->insert(
            table   => 'torrent_tags',
            records => [
              {ih => $past, tag_id => $id->( 'alpha' ), assigned_on => 1, %$bad}
            ] );
    },
    'invalid assignment' );
}
$invalid->(
  sub {
    $db->insert(
             table   => 'torrent_tags',
             records => [ {ih => $past, tag_id => $personal, assigned_on => 1} ]
    );
  },
  'duplicate assignment' );
$invalid->(
  sub {
    $db->update(
                 table => 'tags',
                 where => {tag_id => $personal},
                 set   => {status => 'REDIRECTED', replacement_tag_id => $alias}
    );
  },
  'redirect cycle' );
$db->close;
$db->initialize;
$h = $db->{dbh};
$run->( 1 );
is_deeply $active->( $ih ), [qw(A.lpha alpha)], 'restart preserves suppression';
$db->delete_tag( $personal );
is $id->( 'Alpha' ), undef, 'deletion forgets aliases';
is_deeply $active->( $past ), [], 'deletion forgets assignments';
$run->( 1 );
is_deeply $active->( $other ), ['Alpha'], 'deleted spelling allowed again';
$h->do(
   "UPDATE torrent_occurrences SET tag_inspected_on=NULL WHERE path='C.torrent'"
);
is $run->(), 1, 'one-time backfill';
is $run->(), 0, 'backfill completed';
$add->( 'D', 'z', 'Rollback' );
$h->do(
"CREATE TEMP TRIGGER forced BEFORE INSERT ON torrent_tags BEGIN SELECT RAISE(ABORT,'forced failure'); END"
);
$invalid->( sub { $run->() }, 'failed assignment rolls back occurrence' );
is $h->selectrow_array(
         "SELECT count(*) FROM torrent_occurrences WHERE path='D.torrent'" ), 0,
    'no premature inspection marker';
$h->do( 'DROP TRIGGER forced' );
is $run->(), 1, 'retry acquires assignment';
my $utf8 = "caf\xc3\xa9";
$library->rename( $id->( 'Alpha' ), 'Alternate' );
$add->( 'E', 'q', 'Alpha', 'Alternate', $utf8, "\xff" );
is $run->(), 1, 'new identity acquired through alias';
my ( $new_ih ) = $h->selectrow_array(
                  "SELECT ih FROM torrent_occurrences WHERE path='E.torrent'" );
is_deeply $active->( $new_ih ), [ 'Alternate', $utf8 ],
    'new alias and canonical converge, UTF-8 preserved, invalid bytes skipped';
$run->( 1 );
is_deeply $active->( $new_ih ), [ 'Alternate', $utf8 ],
    'non-ASCII tags stable across reacquisition';
$invalid->( sub { $library->create( "\xc2\xa0" ) }, 'Unicode whitespace only' );
$invalid->( sub { $library->create( "bad\x00name" ) }, 'embedded NUL' );
$invalid->(
  sub {
    $db->insert(
                 table   => 'tags',
                 records => [
                              {
                               tag                => 'self',
                               status             => 'REDIRECTED',
                               replacement_tag_id => $id->( 'Alpha' ),
                               discovered_on      => 1}
                 ] );
  },
  'cannot chain alias' );
is scalar @{$h->selectall_arrayref( 'PRAGMA foreign_key_check' )}, 0,
    'foreign keys intact';
my ( $year, $zero, $negative, $large ) =
    ( '2025', '0', '-1', '1234567890123456789012345' );
$add->( 'INT', 'n', \$year, '2025', '02025', \$zero, \$negative, \$large );
my $result     = $injector->compare( $scan );
my ( $record ) = values %{$result->{decoded}};
my $list       = $record->{outer}{metadata}{taglist};
is $injector->retain( $result ), 1,        'mixed typed list acquired';
is ref $list->[0],               'SCALAR', 'original integer retained';
is ref $list->[1],               '',       'original string retained';
is_deeply $active->( $record->{ih} ),
    [ sort ( '-1', '0', '02025', '2025', $large ) ],
    'one label per exact spelling with no numeric conversion';
$library->remove( $record->{ih}, $id->( '2025' ) );
$run->( 1 );
is_deeply $active->( $record->{ih} ), [ sort ( '-1', '0', '02025', $large ) ],
    'integer reacquisition respects suppression';
$library->rename( $id->( '2025' ), 'Year.2025' );
$add->( 'INT2', 'r', \$year );
is $run->(), 1, 'integer-only list acquired';
my ( $int_ih ) = $h->selectrow_array(
               "SELECT ih FROM torrent_occurrences WHERE path='INT2.torrent'" );
is_deeply $active->( $int_ih ), ['Year.2025'], 'integer follows redirect';
is $run->(), 0, 'unchanged scan skips integer tags';
$db->verify;
$db->close;
done_testing;
