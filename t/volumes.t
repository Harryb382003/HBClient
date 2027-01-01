use v5.40;
use common::sense;

use Cwd        qw(abs_path);
use File::Temp qw(tempdir);
use Test::More;

use HBClient::Config;
use HBClient::DB::Core;
use HBClient::Injector::Volume;
use HBClient::Source::Core;
use HBClient::Source::Volume;

local $ENV{HOME} = tempdir( CLEANUP => 1 );
my $root  = abs_path( tempdir( CLEANUP => 1 ) );
my $uuid  = 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE';
my $other = 'AAAAAAAA-BBBB-CCCC-DDDD-FFFFFFFFFFFF';
my $file  = "$root/example.torrent";
open my $out, '>', $file or die $!;
close $out;
my $cfg = "$root/config";
open my $settings, '>', $cfg or die $!;
print $settings
"[discovery]\nunknown_volume=exclude\n[volumes]\nreadonly=$uuid\nreadonly=$other\n";
close $settings;
my $read = HBClient::Config->new( config_path => $cfg );
is( $read->get( 'volumes' )->{$other}, 'readonly', 'repeated keys' );
open $settings, '>>', $cfg or die $!;
print $settings "include=" . lc( $uuid ) . "\n";
close $settings;
eval { HBClient::Config->new( config_path => $cfg ) };
like( $@, qr/volume_permission_conflict/, 'case independent conflict' );
eval { HBClient::Config->new( unknown_volume => 'write' ) };
like( $@, qr/unknown_volume/, 'reject unknown mode' );
eval { HBClient::Config->new( volumes => {bogus => 'readonly'} ) };
like( $@, qr/permission/, 'reject malformed UUID' );
my $row = {
           volume_uuid => $uuid,
           name        => 'Test volume',
           mount_point => $root,
           writable    => 1,
           capacity    => 500,
           internal    => 0,
           removable   => 1,
           ejectable   => 1,
           filesystem  => 'test'};
my $rows  = [$row];
my $probe = sub {
  if ( $_[0] eq 'mount' ) { return ( 'disk', $root ); }
  return $uuid;
};
my $snapshot = sub { die "probe failed\n" unless defined $rows; return $rows; };
my $volume =
    HBClient::Source::Volume->new( probe => $probe, snapshot => $snapshot );
my $db = HBClient::DB::Core->new( root => tempdir( CLEANUP => 1 ) );
$db->db_create;
my $scan = sub {
  my $source =
      HBClient::Source::Core->new(
                                   config          => $_[0],
                                   volume_snapshot => $snapshot,
                                   volume_probe    => $probe );
  return HBClient::Injector::Volume->discover( $db, $source, [$root] );
};
for my $mode ( qw(ask exclude) ) {
  my $result = $scan->( HBClient::Config->new( unknown_volume => $mode ) );
  is( $result->{directories}, 0, "$mode never traversed" );
}
my $saved =
    $db->select( table => 'volumes', fields => [qw(name discovered_on)] );
is( scalar @$saved, 1, 'retain excluded volume without duplication' );
my $result = $scan->( $read );
is( $result->{files}{$file}{permission},
    'readonly', 'readonly discovery allowed' );
eval { $volume->require_write( $read, $file, $uuid ) };
like( $@, qr/volume_readonly_violation/, 'reject writes' );
my $allow = HBClient::Config->new( volumes => {$uuid => 'include'} );
ok( $volume->require_write( $allow, $file, $uuid ),
    'write eligibility verified' );
eval { $volume->require_write( $allow, $file, $other ) };
like( $@, qr/changed/, 'reject changed identity' );
$row->{writable} = 0;
is( $scan->( $allow )->{files}{$file}{permission},
    'readonly', 'OS restriction wins' );
$row->{mount_point} = undef;
$row->{name}        = 'Renamed';
my $plan = $volume->plan( $allow );
is( $plan->{registry}{$uuid}{availability},
    'UNMOUNTED', 'present without mount' );
HBClient::Injector::Volume->reconcile( $db, $plan );
my $known = $db->select(
                      table  => 'volumes',
                      fields => [qw(volume_uuid name mount_point discovered_on)]
);
is( $known->[0]{mount_point}, $root,     'historical mount preserved' );
is( $known->[0]{name},        'Renamed', 'refresh name' );
is( $known->[0]{discovered_on},
    $saved->[0]{discovered_on},
    'preserve first observation' );
$rows = [];
is( $volume->plan( $allow, $known )->{registry}{$uuid}{availability},
    'OFFLINE', 'complete inventory' );
$rows = undef;
is( $volume->plan( $allow, $known )->{registry}{$uuid}{availability},
    'UNKNOWN', 'probe failure' );
$rows = [ $row, {%$row} ];
$plan = $volume->plan( $allow, $known );
is( $plan->{issues}[0]{condition}, 'volume_uuid_conflict', 'clones deferred' );
is( scalar @{$plan->{observations}}, 0, 'no ambiguous writes' );
$rows = [ {%$row, volume_uuid => undef} ];
is( $volume->plan( $allow, $known )->{issues}[0]{condition},
    'volume_uuid_missing', 'missing UUID' );
$db->verify;
$db->close;
done_testing;
