use v5.40;
use common::sense;

use File::Copy qw(copy);
use File::Temp qw(tempdir);
use Test::More;
use feature qw(signatures);

use HBClient::Config;
use HBClient::DB::Core;
use HBClient::Torrent::Identity ();
use HBClient::Utils             qw(duration_seconds);

my $root = tempdir( CLEANUP => 1 );
local $ENV{HOME} = tempdir( CLEANUP => 1 );
my $path = "$ENV{HOME}/.hbclientrc";
write_config( "$root/.hbclientrc", "[backup]\nbackup_qty=42\n" );

sub write_config ( $file, $text ) {
  open my $out, '>:raw', $file or die $!;
  print {$out} $text;
  close $out or die $!;
}
my %defaults = (
                 unknown_volume           => 'ask',
                 volumes                  => {},
                 installed_clients        => [],
                 excluded_directories     => [],
                 maximum_batch_datasets   => 100,
                 maximum_batch_operations => 10000,
                 sql_batch_size           => 100,
                 backup_qty               => 3,
                 backup_interval          => 86400,
                 backup_operations        => 10000,
                 backup_on_startup        => 1,
                 backup_after_import      => 1,
                 backup_after_recovery    => 1,
                 backup_retry_interval    => 900,
                 early_rotation           => 1,
                 minimum_retained         => 2,
                 space_multiplier         => 1.5,
                 reserve_percent          => 2 );
my $config = HBClient::Config->new( root => $root );
for my $name ( sort keys %defaults ) {
  is_deeply $config->get( $name ), $defaults{$name}, "default $name";
}
ok !-e $path, 'default lookup does not create a user file';
copy( '.hbclientrc', $path ) or die $!;
is_deeply( HBClient::Config->new( root => $root ),
           $config, 'commented template leaves defaults intact' );
open my $input, '<', $path or die $!;
my @example = <$input>;
close $input;
my $count = 0;

for my $line ( @example ) {
  next if $line =~ /^# (?:include|exclude|readonly) = /;
  if ( $line =~ m{^# (?:~/foo/bar/|qbittorrent)$} ) { ++$count; }
  if ( $line =~ s/^# ([a-z_]+) = /$1 = / )          { ++$count; }
}
is $count, scalar( keys %defaults ) - 1, 'all settings have commented examples';
write_config( $path, join( '', @example ) );
is_deeply( HBClient::Config->new( root => $root ),
           $config, 'all example values match defaults' );
my %durations = (
                  '0'   => 0,
                  '30s' => 30,
                  '15m' => 900,
                  '2h'  => 7200,
                  '1d'  => 86400,
                  '2w'  => 1209600 );
for my $value ( sort keys %durations ) {
  is duration_seconds( $value ), $durations{$value}, "duration $value";
}
for my $invalid ( '', '-1h', '5', '0h', '5M', '2.5d', '1h30m',
                  '9223372036854775807w' )
{
  eval { duration_seconds( $invalid ) };
  ok $@, "reject duration '$invalid'";
}
my $valid = <<'INI';
[database]
sql_batch_size = 2 # verified writes
[backup]
backup_qty = 2
backup_interval = 0
backup_operations = 0
backup_retry_interval = 2h
backup_after_import = 0
backup_on_startup = 0
backup_after_recovery = 0
early_rotation = 0
minimum_retained = 3
space_multiplier = 2.25
[storage]
; optional reserve
reserve_percent = 3.5
INI
$valid =~ s/\n/\r\n/g;
write_config( $path, $valid );
is( HBClient::Config->new()->get( 'sql_batch_size' ),
    2, 'home profile independent of database root' );
my $loaded = HBClient::Config->new( root => $root );
is $loaded->get( 'backup_interval' ),       0,    'disabled interval';
is $loaded->get( 'backup_operations' ),     0,    'disabled operation count';
is $loaded->get( 'backup_retry_interval' ), 7200, 'duration parsed';
is $loaded->get( 'reserve_percent' ),       3.5,  'decimal reserve';
my $override = HBClient::Config->new(
                                      root            => $root,
                                      backup_qty      => 5,
                                      backup_interval => '2d' );
is $override->get( 'backup_qty' ),      5,      'runtime overrides file';
is $override->get( 'backup_interval' ), 172800, 'runtime duration parsed';
is $override->get( 'sql_batch_size' ),  2,      'other settings unchanged';
write_config( "$root/custom", "[backup]\nbackup_qty=4\n" );
my $custom =
    HBClient::Config->new( root => $root, config_path => "$root/custom" );
is $custom->get( 'backup_qty' ), 4, 'explicit path replaces default location';
is $custom->get( 'sql_batch_size' ), 100, 'no implicit merge with profile';

for my $bad_path ( "$root/missing", $root ) {
  eval { HBClient::Config->new( config_path => $bad_path ) };
  like $@, qr/Cannot read configuration/, 'invalid explicit path';
}
my $db = HBClient::DB::Core->new(
                         root        => $root,
                         space_probe => sub { return ( 100000000, 100000000 ); }
);
$db->db_create;
my $status = $db->backup_status;
is $status->{reserve_bytes}, 3500000, 'reserve passed to storage';
is $status->{warning_bytes}, 3500000 + 4.25 * $status->{current_bytes},
    'forecast uses quantity and multiplier';
my @sizes;
my %data = map { sprintf( '%040x', $_ ) => {n => $_} } 1 .. 5;
$db->{dbh}->do( 'CREATE TABLE items(ih TEXT PRIMARY KEY,n INTEGER)' );
$db->verified_batches(
  \%data,
  validate => \&HBClient::Torrent::Identity::validate,
  write    => sub ( $ih, $row ) {
    $db->{dbh}->do( 'INSERT INTO items VALUES(?,?)', undef, $ih, $row->{n} );
    return {ih => $ih};
  },
  read => sub ( $identities ) {
    my $keys = [ map { $identities->{$_}{ih} } sort keys %$identities ];
    push @sizes, scalar @$keys;
    my $list = join( ',', ( '?' ) x @$keys );
    return
        $db->{dbh}
        ->selectall_hashref( "SELECT * FROM items WHERE ih IN ($list)",
                             'ih', undef, @$keys );
  } );
is_deeply \@sizes, [ 2, 2, 1 ], 'profile batch size applied';
my @snapshots = map { $db->backup } 1 .. 3;
is $db->backup_status->{count}, 2, 'configured rotation works';
ok !-e $snapshots[0] && !-e "$snapshots[0].json", 'oldest pair retired';
$db->close;
$db = HBClient::DB::Core->new(
                         root            => $root,
                         backup_qty      => 1,
                         reserve_percent => 1,
                         space_probe => sub { return ( 100000000, 100000000 ); }
);
$db->initialize;
is $db->backup_status->{reserve_bytes}, 1000000, 'runtime override reaches DB';
is $db->backup_status->{count}, 2, 'configuration change alone never purges';
$db->close;

for my $bad (
              [ '[Backup]',                             qr/Unknown section/ ],
              [ 'backup_qty=2',                         qr/belongs in/ ],
              [ "[database]\nbackup_qty=2",             qr/belongs in/ ],
              [ "[backup]\nbackpu_qty=3",               qr/Unknown setting/ ],
              [ "[backup]\nbackup_qty=1\nbackup_qty=2", qr/Duplicate/ ],
              [ "[backup]\nbackup_qty",                 qr/Expected/ ],
              [ "[backup]\nbackup_qty=0",               qr/backup_qty/ ],
              [ "[backup]\nbackup_operations=-1",       qr/backup_operations/ ],
              [ "[backup]\nbackup_interval=abc",        qr/backup_interval/ ],
              [
                "[backup]\nbackup_retry_interval=0", qr/backup_retry_interval/
              ],
              [ "[backup]\nbackup_on_startup=yes", qr/boolean/ ],
              [ "[backup]\nminimum_retained=1",    qr/minimum_retained/ ],
              [ "[backup]\nspace_multiplier=.5",   qr/space_multiplier/ ],
              [ "[storage]\nreserve_percent=100",  qr/reserve_percent/ ],
              [ "[database]\nsql_batch_size=1.5",  qr/positive integer/ ] )
{
  write_config( $path, $bad->[0] );
  eval { HBClient::Config->new( root => $root, backup_qty => 7 ) };
  my $error = $@;
  like $error, qr/\Q$path\E line \d+/,
      'diagnostic identifies configuration location';
  like $error, $bad->[1], 'invalid file rejected even with override';
}
eval { HBClient::DB::Core->new( root => $root ) };
like $@, qr/line 2.*sql_batch_size='1.5'/,
    'DB error identifies bad setting and value';
open my $log, '<', "$root/logs/errors.log" or die $!;
ok scalar( grep {/configuration_invalid/} <$log> ), 'classified by Errors.pm';
close $log;
write_config( $path, "" );
eval { HBClient::Config->new( retain => 2 ) };
like $@, qr/Unknown runtime setting/, 'obsolete key rejected';
write_config(
  $path,
qq{[exclude]\n/example/Backup #1\n/offline/old ; data\n~/test dir/\n[installed clients]\nqbittorrent\ndeluge\n}
);
my $paths = HBClient::Config->new( root => $root );
is_deeply $paths->get( 'installed_clients' ), [qw(qbittorrent deluge)],
    'client identifiers';
is_deeply $paths->get( 'excluded_directories' ),
    [ '/example/Backup #1', '/offline/old ; data', "$ENV{HOME}/test dir/" ],
    'literal characters, offline paths and home expansion';
is_deeply(
           HBClient::Config->new(
                                  root                 => $root,
                                  excluded_directories => ['/custom']
           )->get( 'excluded_directories' ),
           ['/custom'],
           'runtime list replaces profile' );

for my $bad ( 'relative', '~/../other', "/a\0b", '~someone/path' ) {
  write_config( $path, "[exclude]\n$bad\n" );
  eval { HBClient::Config->new( root => $root ) };
  like $@, qr/line 2.*excluded_directories/, 'invalid path rejected';
}
write_config( $path, "[installed clients]\n../module\n" );
eval { HBClient::Config->new( root => $root ) };
like $@, qr/line 2.*client name/, 'reject path as client name';
done_testing;
