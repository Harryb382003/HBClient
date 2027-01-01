use v5.40;
use common::sense;
use feature qw(signatures);
use Test::More;
use File::Copy qw(copy);
use File::Temp qw(tempdir);
use HBClient::DB::Core;
use HBClient::Scheduler::Backup;

local $ENV{HOME} = tempdir( CLEANUP => 1 );

my $root      = tempdir( CLEANUP => 1 );
my $available = 100000000;
my $writer    = sub ( $qty ) {
  open my $config, '>', "$root/.hbclientrc" or die $!;
  print {$config} "[backup]\nbackup_qty=$qty\nearly_rotation=0\n";
  close $config or die $!;
  my $db = HBClient::DB::Core->new(
                         root        => $root,
                         config_path => "$root/.hbclientrc",
                         space_probe => sub { return ( 100000000, $available ) }
  );
  if   ( -f "$root/hbclient.db" ) { $db->initialize; }
  else                            { $db->db_create; }
  return $db;
};
my $db  = $writer->( 3 );
my @old = map { $db->backup } 1 .. 3;
$db->close;
$db = $writer->( 10 );
is $db->backup_status->{count}, 3, 'increase leaves existing inventory alone';
ok !$db->backup_status->{retention}{deferred},
    'increase does not defer rotation';
push @old, map { $db->backup } 1 .. 7;
is_deeply $db->backup_status->{backups}, \@old, 'grows to ten';
push @old, $db->backup;
ok !-e shift( @old ), 'rotation resumes at higher target';
$db->close;
$db = $writer->( 3 );
my $status = $db->backup_status;
is_deeply $status->{backups}, \@old, 'no purge on configuration load';
is $status->{retention}{target}, 3, 'new target';
ok $status->{retention}{deferred}, 'purge pending';
my $epoch = $status->{retention}{changed_epoch};
ok $epoch && $epoch <= time, 'change timestamp';
my @new;
push @new,
    HBClient::Scheduler::Backup->new( db => $db )->run( ready => 1 )->{path};
is $db->backup_status->{count}, 11, 'startup backup counts without purging';
$available = 0;
eval { $db->backup };
like $@, qr/Not enough space/, 'failed attempt';
$available = 100000000;
is $db->backup_status->{retention}{replacements}, 1, 'failure did not count';
$db->close;
$db = $writer->( 3 );
is $db->backup_status->{retention}{changed_epoch}, $epoch,
    'restart keeps change time';
push @new, $db->backup;
is $db->backup_status->{count}, 12, 'two replacements retain original ten';
push @new, $db->backup( clock => sub { return $epoch - 3600 } );
is_deeply $db->backup_status->{backups}, [ sort @new ],
    'third replacement keeps the three by publication order';
ok !$db->backup_status->{retention}{deferred}, 'deferred purge complete';
for my $old ( @old ) { ok !-e $old && !-e "$old.json", 'old pair removed'; }
$db->close;
$db = $writer->( 2 );
$db->backup;
$db->close;
$db = $writer->( 6 );
ok !$db->backup_status->{retention}{deferred},
    'increase above inventory cancels pending purge';
is $db->backup_status->{count}, 4, 'nothing removed on cancellation';
$db->backup;
$db->close;
$db = $writer->( 3 );
$db->backup;
$db->close;
$db = $writer->( 2 );
is $db->backup_status->{retention}{replacements}, 0,
    'second reduction starts fresh';
my $missing = $db->backup;
unlink $missing, "$missing.json" or die $!;
my $warning = '';
local $SIG{__WARN__} = sub { $warning .= shift };
my $first = $db->backup;
like $warning, qr/Waiting for 2 available replacements/,
    'missing replacement blocks purge';
ok $db->backup_status->{retention}{deferred}, 'still pending';
my $second = $db->backup;
is_deeply $db->backup_status->{backups}, [ $first, $second ],
    'replacement replenished';
$db->close;
$db = $writer->( 1 );
my $last = $db->backup;
is_deeply $db->backup_status->{backups}, [$last], 'one requested, one retained';
$db->close;

# Upgrade an existing profile with more snapshots than the new setting.
my $legacy     = tempdir( CLEANUP => 1 );
my $migrations = tempdir( CLEANUP => 1 );
for my $file ( glob 'share/migrations/000[1-4]_*.sql' ) {
  copy( $file, $migrations ) or die $!;
}
$db = HBClient::DB::Core->new(
                               root       => $legacy,
                               migrations => $migrations,
                               backup_qty => 4 );
$db->db_create;
my @legacy_paths = map { $db->backup } 1 .. 4;
$db->close;
$db = HBClient::DB::Core->new( root => $legacy, backup_qty => 2 );
$db->initialize;
is $db->backup_status->{count}, 5,
    'migration keeps four originals and safety copy';
is $db->backup_status->{retention}{replacements}, 0, 'migration copy excluded';
my $replacement = $db->backup;
my $external =
    DBI->connect( "dbi:SQLite:dbname=$replacement", '', '', {RaiseError => 1} );
$external->do( 'DELETE FROM schema_migrations' );
$external->disconnect;
$warning = '';
my $valid = $db->backup;
like $warning, qr/retention deferred.*SHA-256 mismatch/,
    'checksum failure defers purge';
is $db->backup_status->{count}, 7, 'failed preflight retires nothing';
ok $db->backup_status->{retention}{deferred}, 'purge remains pending';
unlink $replacement, "$replacement.json" or die $!;
my $latest = $db->backup;
is_deeply $db->backup_status->{backups}, [ $valid, $latest ],
    'retry retains valid replacements';
$db->close;

# Even on the threshold attempt, low space authorizes just one retirement.
my $limited = tempdir( CLEANUP => 1 );
my $oldest;
my $probe = sub {
  if ( defined $oldest && !-e $oldest ) { return ( 100000000, 100000000 ); }
  return ( 100000000, $available );
};
$db = HBClient::DB::Core->new(
                               root        => $limited,
                               backup_qty  => 4,
                               space_probe => $probe );
$db->db_create;
my @originals = map { $db->backup } 1 .. 4;
$oldest = $originals[0];
$db->close;
$db = HBClient::DB::Core->new(
                               root        => $limited,
                               backup_qty  => 3,
                               space_probe => $probe );
$db->initialize;
my @saved = map { $db->backup } 1 .. 2;
$available = $db->backup_status->{execution_bytes} - 1;
push @saved, $db->backup;
ok !-f $oldest, 'one early retirement';
is $db->backup_status->{count}, 6, 'no bulk removal on early rotation attempt';
ok $db->backup_status->{retention}{deferred},
    'still pending after early rotation';
push @saved, $db->backup;
is_deeply $db->backup_status->{backups}, [ @saved[ 1 .. 3 ] ],
    'normal space permits cleanup on next successful attempt';
$db->close;
done_testing;
