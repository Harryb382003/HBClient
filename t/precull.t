use v5.40;
use common::sense;

use Cwd        qw(abs_path);
use File::Temp qw(tempdir);
use JSON::PP   qw(decode_json);
use Test::More;

use HBClient::DB::Core;
use HBClient::Errors;
use HBClient::Injector::Local;
use HBClient::Injector::Volume;
use HBClient::Source::Core;

local $ENV{HOME} = tempdir( CLEANUP => 1 );
my $root = tempdir( CLEANUP => 1 );
my $dir  = abs_path( tempdir( CLEANUP => 1 ) );
my $uuid = 'AAFFAAFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF';
my $db   = HBClient::DB::Core->new( root => $root );
$db->db_create;
my $errors = HBClient::Errors->new( root => $root );
my $source = HBClient::Source::Core->new(
  unknown_volume => 'readonly',
  volume_probe   => sub {
    if ( $_[0] eq 'mount' ) { return ( 'disk', $dir ); }
    return $uuid;
  },
  volume_snapshot => sub {
    return [
             {
              name        => 'Test',
              volume_uuid => $uuid,
              mount_point => $dir,
              writable    => 1} ];
  } );
my $injector = HBClient::Injector::Local->new( db => $db, errors => $errors );
my $save     = sub {
  my ( $name, $text ) = @_;
  open my $out, '>:raw', "$dir/$name.torrent" or die $!;
  print $out $text;
  close $out;
};
my $scan =
    sub { return HBClient::Injector::Volume->discover( $db, $source, [$dir] ); };
my $bytes = 'd4:infod4:name1:xee';
$save->( 'a', $bytes );
$save->( 'b', $bytes );
$save->( 'c', 'd7:comment1:y4:infod4:name1:xee' );
my $mixed = $scan->();
$mixed->{files}{"$dir/b.torrent"}{permission} = 'include';
my $preview = $injector->compare( $mixed );
my ( $key ) = keys %{$preview->{changes}};
is( scalar @{$preview->{changes}{$key}{occurrences}},
    3, 'retain the writable representative alongside both protected copies' );
$mixed->{files}{"$dir/a.torrent"}{permission} = 'include';
my $ordinary = $injector->compare( $mixed );
is scalar @{$ordinary->{changes}{$key}{occurrences}}, 3,
    'ordinary scan retains both writable duplicates';
my $consolidate =
    $injector->compare( $mixed, cleanup => {consolidate_metadata => 1} );
is scalar @{$consolidate->{changes}{$key}{occurrences}}, 3,
    'metadata cleanup does not opt into deduplication';
my $cleanup = $injector->compare( $mixed, cleanup => {deduplicate => 1} );
is scalar @{$cleanup->{changes}{$key}{occurrences}}, 2,
    'explicit cleanup can pre-cull writable copies';
eval { $injector->compare( $mixed, cleanup => {deduplicate => 'false'} ) };
ok $@, 'invalid choice cannot enable culling';
my $first = $injector->compare( $scan->() );
is( $first->{counts}{hashed},      3, 'hash each new location' );
is( $first->{counts}{decoded},     2, 'decode once per digest' );
is( $first->{counts}{variant_md5}, 1, 'known ih trap' );
is( $first->{counts}{identities},  1, 'one identity' );
is( $injector->retain( $first ),   3, 'readonly duplicates retained' );
$db->close;
$db->initialize;
my $warm = $injector->compare( $scan->() );
is( $warm->{counts}{unchanged}, 3, 'restart reuses fingerprint' );
is( $warm->{counts}{decoded},   0, 'no decoding' );
is( $injector->retain( $warm ), 0, 'no redundant writes' );
$save->( 'd', $bytes );
my $again = $injector->compare( $scan->() );
is( $again->{counts}{hashed},    1, 'one new location' );
is( $again->{counts}{decoded},   0, 'existing digest reused' );
is( $injector->retain( $again ), 1, 'new hbid independent' );
$save->( 'a', 'd7:comment2:yy4:infod4:name1:xee' );
my $changed = $scan->();
$save->( 'a', 'd7:comment3:yyy4:infod4:name1:xee' );
is( $injector->compare( $changed )->{counts}{failed},
    1, 'reject change between discovery and read' );
my $update = $injector->compare( $scan->() );
is( $update->{counts}{variant_ih}, 1, 'trap across executions' );
is( $injector->retain( $update ),  1, 'same ih refreshes fingerprint' );
$save->( 'a',   'd4:infod4:name1:zee' );
$save->( 'bad', 'invalid' );
my $bad = $injector->compare( $scan->() );
is( $bad->{issues}{"$dir/a.torrent"},
    'occurrence_identity_changed', 'do not reassign hbid' );
is( $bad->{issues}{"$dir/bad.torrent"},
    'torrent_decode_failed', 'invalid input isolated' );
is( $bad->{counts}{unchanged}, 3, 'other records continue' );

for my $label ( qw(5:UTF-8 4:utf8 6:SECRET 0: i1e) ) {
  $save->( "enc" . length( $label ) . substr( $label, 0, 1 ),
           "d8:encoding" . $label . "4:infod4:name1:vee" );
}
$save->( 'duplicate', 'd8:encoding6:SECRET4:infod4:name1:vee' );
my $inspect = $injector->compare( $scan->() );
is $inspect->{counts}{unexpected_encodings}, 3,
    'unexpected declarations once per digest';
is $injector->retain( $inspect ), 6,
    'unusual declarations do not reject occurrences';
is $injector->compare( $scan->() )->{counts}{unexpected_encodings}, 0,
    'cached files do not repeat notices';
$db->close;
open my $dev, '<:raw', "$root/DEV/errors.log" or die $!;
my @logs = <$dev>;
unlike join( '', @logs ), qr/SECRET/,
    'raw declaration excluded from diagnostics';
my @encoding = grep { $_->{condition} eq 'unexpected_encoding' }
    map { decode_json( $_ ) } @logs;
ok scalar @encoding, 'unexpected declaration reaches DEV';
is $encoding[0]{dispatch},       'generic',  'no dedicated handler required';
is $encoding[0]{context}{field}, 'encoding', 'field retained';
like $encoding[0]{context}{ih}, qr/^[a-f0-9]{40}$/, 'torrent identifiable';
my ( $notice ) = grep { $_->{condition} eq 'known_ih_unrecognized_md5' }
    map { decode_json( $_ ) } @logs;
is( $notice->{dispatch}, 'generic', 'variant reaches DEV diagnostics' );
like( $notice->{context}{md5},
      qr/^[a-f0-9]{32}$/, 'diagnostic includes digest' );
ok( defined $notice->{context}{decode_us}, 'diagnostic records elapsed time' );
close $dev;
done_testing;
