use v5.40;
use common::sense;
use feature qw(signatures);
use Test::More;
use File::Temp qw(tempdir);
use Digest::SHA;
use JSON::PP qw(decode_json);
use HBClient::DB::Core;

local $ENV{HOME} = tempdir( CLEANUP => 1 );

# Measure real SQLite images. Make the restore source substantially larger
# so using the blank schema size for both operations would fail the tests.
my $source_root = tempdir( CLEANUP => 1 );
my $source      = HBClient::DB::Core->new( root => $source_root );
my $initial     = $source->initialize( create => 1 );
my $blank_bytes = -s "$source_root/hbclient.db";
$source->transaction(
  sub {
    $source->{dbh}
        ->do( 'CREATE TABLE payload AS SELECT zeroblob(262144) AS data' );
    return {ok => 1};
  } );
my $snapshot = $source->backup;
$source->close;
my $snapshot_bytes = -s $snapshot;
cmp_ok $snapshot_bytes, '>', $blank_bytes, 'restore requires a larger image';
open my $original, '<:raw', $snapshot or die $!;
my $digest = Digest::SHA->new( 256 )->addfile( $original )->hexdigest;
close $original;
my $capacity = 100000000;
my $reserve  = 3000000;

for my $operation ( qw(creation restoration) ) {
  my $creating = $operation eq 'creation';
  my %options =
      $creating
      ? ( create => 1 )
      : ( restore => $snapshot, expected_id => $initial->{database_id} );
  my $bytes = $creating ? $blank_bytes : $snapshot_bytes;
  for my $case ( qw(sufficient boundary short unknown dropped lost_probe) ) {
    subtest "$operation $case" => sub {
      my $root = tempdir( CLEANUP => 1 );
      my @targets;
      my $attempt = 0;
      my $retry   = 0;
      my $db = HBClient::DB::Core->new(
        root            => $root,
        reserve_percent => 3,
        space_probe     => sub ( $target ) {
          push @targets, $target;
          ++$attempt;
          if ( $retry || $case eq 'sufficient' ) {
            return ( $capacity, $capacity );
          }
          if ( $attempt == 1 ) {
            if ( $case eq 'unknown' ) { die "simulated probe failure\n"; }
            if ( $case eq 'short' ) {
              return ( $capacity, $reserve + $bytes - 1 );
            }
            return ( $capacity, $reserve + $bytes );
          }
          if ( $case eq 'dropped' )    { return ( $capacity, $reserve - 1 ); }
          if ( $case eq 'lost_probe' ) { return ( $capacity, undef ); }
          return ( $capacity, $reserve );
        } );
      my $warning = '';
      local $SIG{__WARN__} = sub { $warning .= shift };
      my $result  = eval { $db->initialize( %options ) };
      my $failure = $@;
      if ( $case eq 'sufficient' || $case eq 'boundary' ) {
        is $failure, '', 'admitted';
        if ( $case eq 'boundary' ) {
          like $warning, qr/Not enough space for the next backup/,
              'future backup remains advisory';
        }
      } else {
        my $unknown = $case eq 'unknown' || $case eq 'lost_probe';
        my $early   = $case eq 'unknown' || $case eq 'short';
        is $attempt, ( $early ? 1 : 2 ), 'stopped at the correct assessment';
        if ( $unknown ) {
          like $failure,
              qr/Cannot determine available space for database $operation/,
              'unknown capacity blocks';
        } else {
          like $failure,
              qr/Not enough space for database $operation.*free at least 1 B /,
              'exact deficit';
        }
        opendir my $directory, $root or die $!;
        my @files =
            grep { -f "$root/$_" && $_ ne 'hbclient.lock' } readdir $directory;
        closedir $directory;
        is_deeply \@files, [],
            'no installed database, checksum or abandoned stage';
        open my $log, '<', "$root/logs/errors.log" or die $!;
        my $event = decode_json( scalar <$log> );
        close $log;
        is $event->{condition},
            ( $unknown ? 'profile_probe_failed' : 'profile_space_low' ),
            'classified through Errors';
        $retry  = 1;
        $result = $db->initialize( %options );
      }
      ok !( grep { $_ ne $root } @targets ),
          'all checks used destination profile';
      is_deeply $db->verify, $result, 'published database passes verification';
      is -s "$root/hbclient.db", $bytes, 'installed expected image';
      unless ( $creating ) {
        is_deeply $result, $initial, 'original identity retained';
        is
            scalar $db->{dbh}
            ->selectrow_array( 'SELECT length(data) FROM payload' ), 262144,
            'restored payload';
      }
      $db->close;
      ok -s "$root/hbclient.db.sha256", 'normal clean shutdown';
    };
  }
}
open my $after, '<:raw', $snapshot or die $!;
my $final_digest = Digest::SHA->new( 256 )->addfile( $after )->hexdigest;
is $final_digest, $digest, 'original snapshot unchanged';
close $after;
done_testing;
