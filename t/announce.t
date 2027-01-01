use v5.40;
use common::sense;

use Cwd        qw(abs_path);
use File::Temp qw(tempdir);
use JSON::PP   qw(decode_json);
use Test::More;

use HBClient::Credentials;
use HBClient::DB::Core;
use HBClient::Errors;
use HBClient::Injector::Announce;
use HBClient::Injector::Local;
use HBClient::Injector::Volume;
use HBClient::Source::Core;

local $ENV{HOME} = tempdir( CLEANUP => 1 );
my $root = tempdir( CLEANUP => 1 );
my $db   = HBClient::DB::Core->new( root => $root );
$db->db_create;
my $errors    = HBClient::Errors->new( root => $root );
my $first     = 'SyntheticSecret1' x 2;
my $other     = 'SyntheticSecret2' x 2;
my $url       = "https://tracker.example/$first/announce";
my $different = "https://tracker.example/$other/announce";
my $unknown   = "http://new.example:2710/$other/announce";
my $ih        = 'a' x 40;
$db->insert( table   => 'trackers',
             records => [ {name => 'Example', discovered_on => 1} ] );
my $id = HBClient::Credentials->store( $db, 1, 'passkey', $first );
$db->update(
             table => 'trackers',
             where => {tracker_id            => 1},
             set   => {default_credential_id => $id} );
$db->insert(
             table   => 'tracker_endpoints',
             records => [
                          {
                           scheme        => 'https',
                           hostname      => 'tracker.example',
                           port          => 443,
                           path_template => '/{passkey}/announce',
                           tracker_id    => 1,
                           status        => 'ACTIVE',
                           discovered_on => 1}
             ] );
my @variants = (
                {
                 announce        => $url,
                 'announce-list' => [
                                      [ $url, $unknown ],
                                      [
                                        'udp://second.example:80/announce',
                                        'wss://web.example/'
                                      ]
                 ]
                },
                {announce => $different},
                {announce => $unknown},
                {announce => "https://a.EmPoRniUm.Is.:443/$first/announce"},
                {announce => "https://empornium.is.example/announce"},
                {
                 'announce-list' => [
                        ['https://forum.example/forums/tracker:12/announce.php']
                 ]
                },
                {announce => "https://tracker.example/announce?passkey=$first"},
                {},
                {announce        => ''},
                {'announce-list' => [ {}, ['https://valid.example/announce'] ]},
                {announce => "https://user:$first\@tracker.example/announce"},
                {announce => 'http://host.example:65536/announce'},
                {announce => 'wss://web.example/'},
                {announce => "https://shared.example/$first/announce"},
                {announce => "https://shared.example/$other/announce"},
                {announce => 'http://[::1]:8080/announce.php'},
                {
                 announce => 'https://tracker.example/announce',
                 comment  => 'https://www.empornium.is/'
                } );
my ( %groups, %decoded );

for my $i ( 0 .. $#variants ) {
  my $md = sprintf '%032x', $i;
  $decoded{$md} = {ih => $ih, outer => $variants[$i]};
  $groups{$ih}{$md} = ['example'];
}
push @{$groups{$ih}{'0' x 32}}, 'copy';
my $report =
    HBClient::Injector::Announce->inspect( $db, $errors, \%decoded, \%groups );
my @observed =
    map { $report->{observations}{sprintf '%032x', $_} } 0 .. $#variants;
my @entries = @{$observed[0]{entries}};
is_deeply [ map { [ @$_{qw(field tier position)} ] } @entries ],
    [
      [ 'announce',      0, 0 ],
      [ 'announce-list', 1, 1 ],
      [ 'announce-list', 1, 2 ],
      [ 'announce-list', 2, 1 ],
      [ 'announce-list', 2, 2 ]
    ],
    'preserve primary and tiers in order';
is $entries[0]{credential_id}, $id, 'matched assigned credential';
is $entries[0]{path_template}, '/{passkey}/announce', 'no secret in endpoint';
is $entries[0]{candidate_id}, $entries[1]{candidate_id},
    'reuses same owner and credential';
is $report->{credentials}->candidate( $entries[2]{candidate_id} ), $other,
    'extract candidate';
is $entries[2]{port},    2710,          'explicit port';
is $entries[4]{status},  'UNSUPPORTED', 'WSS preserved';
is $observed[0]{status}, 'PENDING',     'other endpoints remain candidates';
is $observed[1]{entries}[0]{status}, 'CONFLICT', 'unexpected credential';
is $observed[3]{reason},             'blocked',  'lost domain';
is $observed[4]{status},             'PENDING',  'suffix deception not blocked';
is $observed[5]{entries}[0]{path_template}, '/forums/tracker:12/announce.php',
    'known static structure';

for my $i ( 6, 7, 8, 10, 11, 12, 13, 14 ) {
  is $observed[$i]{status}, 'QUARANTINED',
      "defer unsafe or unsupported variant $i";
}
is $observed[7]{reason},                'missing', 'absent fields';
is $observed[8]{reason},                'empty',   'empty field';
is $observed[9]{status},                'PENDING', 'bad tier isolated';
is $observed[15]{entries}[0]{hostname}, '[::1]',   'IPv6';
is $observed[16]{status}, 'PENDING', 'lost comment does not suppress announce';
my $dbh = $db->{dbh};
is $dbh->selectrow_array( 'SELECT count(*) FROM tracker_endpoints' ), 1,
    'no endpoint assignment';
is $dbh->selectrow_array( 'SELECT count(*) FROM tracker_credentials' ), 1,
    'no credential mutation';
$dbh->do(
"UPDATE tracker_credentials SET credential_value=NULL,legacy_ref='old' WHERE credential_id=1"
);
my $again =
    HBClient::Injector::Announce->inspect( $db, $errors,
                                   {'0' x 32 => $decoded{'0' x 32}}, \%groups );
is $again->{observations}{'0' x 32}{entries}[0]{status}, 'UNAVAILABLE',
    'legacy unresolved';

# Distinct primary fields formerly collapsed into one redacted signature.
my $missing = 'b' x 40;
my $partial = 'c' x 40;
my %extra = (
         ( 'a' x 32 ) => {ih => $missing, outer => {}},
         ( 'b' x 32 ) => {ih => $missing, outer => {announce => ''}},
         ( 'c' x 32 ) => {ih => $partial, outer => {}},
         ( 'd' x 32 ) =>
             {ih => $ih, outer => {announce => 'https://one.example/announce'}},
         ( 'e' x 32 ) =>
             {ih => $ih, outer => {announce => 'https://two.example/announce'}},
);
my %copies = (
               $missing => {( 'a' x 32 ) => [ 1, 2 ], ( 'b' x 32 ) => [3]},
               $partial => {( 'c' x 32 ) => [4], ( 'f' x 32 )      => [5]},
               $ih      => {( 'd' x 32 ) => [6], ( 'e' x 32 )      => [7]}, );
HBClient::Injector::Announce->inspect( $db, $errors, \%extra, \%copies );
for my $file ( qw(DEV/errors.log logs/errors.log) ) {
  open my $fh, '<:raw', "$root/$file" or die $!;
  my @lines = <$fh>;
  unlike join( '', @lines ), qr/SyntheticSecret|https?:\/\//,
      'credentials and URLs concealed';
  my @events = map { decode_json( $_ ) } @lines;
  my @absent =
      grep { ( $_->{condition} // '' ) eq 'trackerless_occurrence' } @events;
  is scalar @absent, 1,
      'only a fully inspected identity without alternatives triggers';
  is $absent[0]{context}{ih}, $missing,  'one notice for unresolved identity';
  is $absent[0]{context}{copy_count}, 3, 'all physical copies across variants';
  my @distinct = grep {
           ( $_->{condition} // '' ) eq 'unknown_tracker_endpoint'
        && ( $_->{context}{md5} // '' ) =~ /\A(?:d{32}|e{32})\z/
  } @events;
  is scalar @distinct, 2, 'both primary endpoints survive diagnostic sampling';
  isnt $distinct[0]{signature}, $distinct[1]{signature},
      'sampling signatures remain distinct';
  for my $condition (
    qw(unknown_tracker_endpoint unknown_credential_format tracker_credential_conflict quarantined_endpoint trackerless_occurrence credential_unavailable)
      )
  {
    ok scalar( grep { ( $_->{condition} // '' ) eq $condition } @events ),
        "$file records $condition";
  }
  my @notices = grep {
           ( $_->{condition} // '' ) eq 'unknown_tracker_endpoint'
        && ( $_->{context}{copy_count} // 0 ) == 3
        && ( $_->{context}{position}   // 0 ) == 2
        && ( $_->{context}{tier}       // 0 ) == 1
  } @events;
  is scalar @notices, 1, 'same endpoint aggregated across three copies';
  is $notices[0]{context}{identity_count}, 1, 'count distinct identities';
}

# A repeated primary URL and tier entry represent one defect.
my @cases = (
              [ 'udp://a.example/announce',       'missing_tracker_port' ],
              [ 'UDP://B.EXAMPLE:6969/ANNOUNCE',  'malformed_announce_path' ],
              [ 'http://c.example:6969/announxe', 'malformed_announce_path' ],
              [
                'udp://d.example:2710/announce:/xy', 'malformed_announce_path'
              ],
              [
                "udp://e.example:80/anno\xE2\x80\x8Bunce",
                'announce_path_contamination'
              ],
              [
                "udp://f.example:80/\x{200B}announce",
                'announce_path_contamination'
              ],
              [
                "https://g.example/$first/announce?key=$other",
                'unknown_credential_format'
              ],
              [
                'https://h.example/shortsecret/announce',
                'unknown_credential_format'
              ],
              [ 'udp://i.example:0/announce', 'malformed_announce_path' ],
              [
                'udp://tracker.empornium.is/announce', 'quarantined_endpoint'
              ], );
my $test_root   = tempdir( CLEANUP => 1 );
my $diagnostics = HBClient::Errors->new( root => $test_root );
my ( %examples, %members );
for my $index ( 0 .. $#cases ) {
  my $md5 = sprintf '%032x', $index;
  my $raw = $cases[$index][0];
  $examples{$md5} = {
           ih    => $ih,
           outer => {
             announce        => $raw,
             'announce-list' => [ [ $raw, 'udp://usable.example:80/announce' ] ]
           }};
  $members{$ih}{$md5} = [ 'a', 'b' ];
}
my $checked =
    HBClient::Injector::Announce->inspect( $db, $diagnostics, \%examples,
                                           \%members );
for my $index ( 0 .. $#cases ) {
  my $md5  = sprintf '%032x', $index;
  my $item = $checked->{observations}{$md5};
  is $item->{entries}[0]{condition}, $cases[$index][1], "classification $index";
  is $item->{status}, 'PENDING', 'alternative remains eligible for inspection';
  is $examples{$md5}{outer}{announce}, $cases[$index][0],
      'no repair during inspection';
}
open my $log, '<:raw', "$test_root/DEV/errors.log" or die $!;
my @reports = <$log>;
unlike join( '', @reports ), qr/SyntheticSecret|shortsecret|:\/\//,
    'no endpoint secrets';
my %conditions;
for ( @reports ) { ++$conditions{decode_json( $_ )->{condition}}; }
is_deeply \%conditions,
    {
     missing_tracker_port        => 1,
     malformed_announce_path     => 4,
     announce_path_contamination => 2,
     unknown_credential_format   => 2,
     quarantined_endpoint        => 1,
     unknown_tracker_endpoint    => 1
    },
    'one diagnostic per problem, not per tier or physical copy';

my $dir = abs_path( tempdir( CLEANUP => 1 ) );
my $source = HBClient::Source::Core->new(
  unknown_volume => 'readonly',
  volume_probe   => sub {
    if ( $_[0] eq 'mount' ) { return ( 'disk', $dir ); }
    return 'AAFFAAFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF';
  },
  volume_snapshot => sub {
    return [
             {
              name        => 'Test',
              volume_uuid => 'AAFFAAFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF',
              mount_point => $dir,
              writable    => 1} ];
  } );
for my $n ( 1, 2 ) {
  open my $fh, '>:raw', "$dir/$n.torrent" or die $!;
  print $fh 'd8:announce', length( $unknown ), ":$unknown",
      '4:infod4:name1:xee';
  close $fh;
}
my $local = HBClient::Injector::Local->new( db => $db, errors => $errors );
my $scan  = HBClient::Injector::Volume->discover( $db, $source, [$dir] );
my $cold  = $local->compare( $scan );
is $cold->{counts}{announce_inspections},       1, 'one inspection per digest';
is $local->retain( $cold ),                     2, 'ordinary retention works';
is $local->compare( $scan )->{counts}{decoded}, 0, 'warm scan skips decoding';
my $backfill = $local->compare( $scan, inspect_known => 1 );
is $backfill->{counts}{announce_inspections}, 1,
    'explicit backfill once per digest';
is $backfill->{counts}{variant_md5}, 0, 'backfill is not a new variant';
$db->close;
done_testing;
