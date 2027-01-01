use v5.40;
use common::sense;

use Cwd        qw(abs_path);
use File::Temp qw(tempdir);
use Test::More;
use Time::HiRes ();

use HBClient::Source::Core;
use HBClient::Source::Local;
use HBClient::Source::Volume;
use HBClient::Config;

local $ENV{HOME} = tempdir( CLEANUP => 1 );

my $root     = abs_path( tempdir( CLEANUP => 1 ) );
my @excluded = map {"$root/managed $_"} 1 .. 4;
my $allowed  = "$root/managed 10";
for my $dir ( @excluded, $allowed ) {
  mkdir $dir or die $!;
  open my $file, '>', "$dir/test.TORRENT" or die $!;
  print $file "not bencoded";
  close $file or die $!;
}
my $path = "$allowed/test.TORRENT";
link $path, "$root/a\nb.torrent" or die $!;
symlink $excluded[0], "$root/alias"        or die $!;
symlink $path,        "$root/link.torrent" or die $!;
mkdir "$root/folder.torrent" or die $!;
my $uuid     = 'abcdef01-1234-5678-90ab-0123456789ab';
my $snapshot = sub {
  return [
           {
            volume_uuid => $uuid,
            mount_point => $root,
            name        => 'Fixture',
            writable    => 1} ];
};
my $calls = 0;
my $probe = sub {
  if ( $_[0] eq 'mount' ) { return ( '/dev/disk1', $root ); }
  ++$calls;
  return $uuid;
};
Time::HiRes::utime( 1700000000.123456, 1700000000.123456, $path ) or die $!;
my $core = HBClient::Source::Core->new(
                          volume_snapshot      => $snapshot,
                          unknown_volume       => 'include',
                          volume_probe         => $probe,
                          excluded_directories => [ @excluded, "$excluded[0]/" ]
);
my $scan =
    $core->discover( [ $root, $allowed, "$excluded[1]/missing.torrent" ] );
is_deeply(
           $scan->{exclusions},
           {map { $_ => {excluded_directories => 1} } @excluded},
           'coordinator combines equivalent paths and records source' );
is_deeply( $scan->{failures}, [],
           'explicit excluded descendant never inspected' );
is( $scan->{pruned}{$excluded[1]}, 2, 'walk and direct input both pruned' );
is( $calls,                        1, 'one UUID probe for two roots' );
is( $scan->{files}{$path}{volume_uuid},
    uc( $uuid ),
    'persistent volume identity' );
is(
    $scan->{files}{$path}{path},
    'managed 10/test.TORRENT',
    'volume-relative path' );
is_deeply(
           HBClient::Source::Core->new(
                                        volume_snapshot => $snapshot,
                                        unknown_volume  => 'include',
                                        volume_probe    => $probe
           )->discover( [$root] )->{pruned},
           {},
           'empty configuration permits discovery' );
eval { HBClient::Source::Local->new() };
like( $@,
      qr/explicit exclusion list/,
      'missing handoff cannot silently disable pruning' );
eval { HBClient::Source::Local->new( config => {} ) };
like( $@, qr/Unknown local/, 'Local rejects configuration objects' );
my $volume = HBClient::Source::Volume->new(
  snapshot => $snapshot,
  probe    => sub {
    if ( $_[0] eq 'mount' ) { return ( '/dev/disk1', $root ); }
    return $uuid;
  } );
$volume->plan( HBClient::Config->new( unknown_volume => 'include' ) );
my $local  = HBClient::Source::Local->new( excluded_directories => \@excluded );
my $result = $local->discover( [ $root, $allowed, $path ], $volume );
is_deeply( [ sort keys %{$scan->{files}} ],
           [ sort keys %{$result->{files}} ],
           'same inventory' );
is( $calls, 2, 'new scan refreshes cache' );

for my $bad ( 'bad UUID', undef, '00000000-0000-0000-0000-000000000000' ) {
  my $failed = HBClient::Source::Core->new(
    volume_snapshot => $snapshot,
    unknown_volume  => 'include',
    volume_probe    => sub {
      if ( $_[0] eq 'mount' ) { return ( '/dev/disk1', $root ); }
      return $bad;
    }
  )->discover( [$path] );
  is( $failed->{failures}[0]{operation},
      'resolve volume',
      'failed probe reported' );
  ok( !exists $failed->{files}{$path}, 'unresolved root deferred' );
}
is_deeply(
           [ sort keys %{$result->{files}} ],
           [ sort ( $path, "$root/a\nb.torrent" ) ],
           'preserve hard links and unusual names, skip links and directories'
);
is( $result->{directories}, 3, 'never enter managed subtrees' );
is_deeply( $result->{pruned}, {map { $_ => 1 } @excluded}, 'all four pruned' );
is_deeply( $result->{failures}, [],                        'clean walk' );
my @info = Time::HiRes::stat( $path );
is( $result->{files}{$path}{mtime}, 1700000000123456, 'microsecond mtime' );
is_deeply(
           $result->{files}{$path},
           {
            permission  => 'include',
            volume_uuid => uc( $uuid ),
            path        => 'managed 10/test.TORRENT',
            device      => $info[0],
            inode       => $info[1],
            size        => $info[7],
            mtime       => 0 + sprintf( '%.0f', $info[9] * 1_000_000 ),
            ctime       => 0 + sprintf( '%.0f', $info[10] * 1_000_000 )
           },
           'retain fingerprint' );
$result = $local->discover(
                            [
                              $excluded[1],
                              "$excluded[2]/absent.torrent",
                              "$root/alias/test.TORRENT"
                            ],
                            $volume );
is_deeply( $result->{files}, {}, 'direct and indirect exclusions' );
is_deeply( $result->{failures}, [],
           'never stat missing child beneath excluded root' );
is( $result->{directories}, 0, 'no directory opened' );
$result = $local->discover( [ "$root/absent", $path ], $volume );
is( scalar @{$result->{failures}}, 1, 'missing root reported' );
ok( $result->{files}{$path}, 'continue after failure' );
eval { $local->discover( ["$allowed/../managed 1"], $volume ) };
like( $@, qr/parent components/, 'reject ambiguous input' );
done_testing;
