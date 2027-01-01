use v5.40;
use common::sense;

use Cwd        qw(abs_path);
use File::Temp qw(tempdir);
use Test::More;

use HBClient::Source::Core;
use HBClient::Source::Local;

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
my $core = HBClient::Source::Core->new(
                       excluded_directories => [ @excluded, "$excluded[0]/" ] );
my $scan = $core->discover( [ $root, "$excluded[1]/missing.torrent" ] );
is_deeply(
           $scan->{exclusions},
           {map { $_ => {excluded_directories => 1} } @excluded},
           'coordinator combines equivalent paths and records source' );
is_deeply( $scan->{failures}, [],
           'explicit excluded descendant never inspected' );
is( $scan->{pruned}{$excluded[1]}, 2, 'walk and direct input both pruned' );
is_deeply( HBClient::Source::Core->new()->discover( [$root] )->{pruned},
           {}, 'empty configuration permits discovery' );
eval { HBClient::Source::Local->new() };
like( $@,
      qr/explicit exclusion list/,
      'missing handoff cannot silently disable pruning' );
eval { HBClient::Source::Local->new( config => {} ) };
like( $@, qr/Unknown local/, 'Local rejects configuration objects' );
my $local  = HBClient::Source::Local->new( excluded_directories => \@excluded );
my $result = $local->discover( [ $root, $allowed, $path ] );
is_deeply( $scan->{files}, $result->{files},
           'handoff returns same inventory as explicit list' );
is_deeply(
           [ sort keys %{$result->{files}} ],
           [ sort ( $path, "$root/a\nb.torrent" ) ],
           'preserve hard links and unusual names, skip links and directories'
);
is( $result->{directories}, 3, 'never enter managed subtrees' );
is_deeply( $result->{pruned}, {map { $_ => 1 } @excluded}, 'all four pruned' );
is_deeply( $result->{failures}, [],                        'clean walk' );
my @info = stat $path;
is_deeply(
           $result->{files}{$path},
           {
            device => $info[0],
            inode  => $info[1],
            size   => $info[7],
            mtime  => $info[9],
            ctime  => $info[10]
           },
           'retain fingerprint' );
$result = $local->discover(
  [ $excluded[1], "$excluded[2]/absent.torrent", "$root/alias/test.TORRENT" ] );
is_deeply( $result->{files}, {}, 'direct and indirect exclusions' );
is_deeply( $result->{failures}, [],
           'never stat missing child beneath excluded root' );
is( $result->{directories}, 0, 'no directory opened' );
$result = $local->discover( [ "$root/absent", $path ] );
is( scalar @{$result->{failures}}, 1, 'missing root reported' );
ok( $result->{files}{$path}, 'continue after failure' );
eval { $local->discover( ["$allowed/../managed 1"] ) };
like( $@, qr/parent components/, 'reject ambiguous input' );
done_testing;
