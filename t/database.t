use v5.40;
use common::sense;
use feature qw(signatures);
use Test::More;
use File::Temp qw(tempdir);
use File::Copy qw(copy);
use HBClient::DB::Core;

local $ENV{HOME} = tempdir( CLEANUP => 1 );

my $root       = tempdir( CLEANUP => 1 );
my $migrations = tempdir( CLEANUP => 1 );
copy( 'share/migrations/0001_database.sql', $migrations ) or die $!;
my $db = HBClient::DB::Core->new( root => $root, migrations => $migrations );
eval { $db->initialize };
like $@, qr/Database missing/, 'missing profile is not a new installation';
my $initial = $db->initialize( create => 1 );
is $initial->{schema_version}, 1, 'first version';
is_deeply $db->verify, $initial, 'integrity and identity';
my $backup = $db->backup;
ok -s $backup, 'online backup';
$db->close;
eval { $db->initialize( create => 1 ) };
like $@, qr/already exists/, 'refuse replacement';
eval { $db->initialize( expected_id => 'wrong' ) };
like $@, qr/Unexpected profile/, 'wrong identity';
is_deeply $db->initialize, $initial, 'reopen';
$db->close;

my $other = tempdir( CLEANUP => 1 );
my $restored =
    HBClient::DB::Core->new( root => $other, migrations => $migrations );
eval { $restored->initialize( restore => "$root/missing" ) };
like $@, qr/Missing backup/, 'missing snapshot';
ok !-e "$other/hbclient.db", 'no partial profile';
is_deeply $restored->initialize( restore => $backup ), $initial,
    'restore original identity';
$restored->close;

# A failed migration must roll back the table as well as the version.
my $second = "$migrations/0002_sample.sql";
open my $sql, '>', $second or die $!;
print $sql "CREATE TABLE sample(id INTEGER); INSERT INTO absent VALUES(1);";
close $sql;
eval { $db->initialize };
like $@, qr/absent/, 'reject broken migration';
open $sql, '>', $second or die $!;
print $sql "CREATE TABLE sample(id INTEGER);";
close $sql;
is $db->initialize->{schema_version}, 2, 'retry creates rolled-back table';
$db->close;
my @snapshots = glob "$root/backups/*.db";
is scalar @snapshots, 3, 'automatic snapshots before both upgrade attempts';
my $old_migrations = tempdir( CLEANUP => 1 );
copy( "share/migrations/0001_database.sql", $old_migrations ) or die $!;
my $older =
    HBClient::DB::Core->new( root => $root, migrations => $old_migrations );
eval { $older->initialize };
like $@, qr/newer/, 'reject future schema';
open $sql, '>>', $second or die $!;
print $sql "-- changed";
close $sql;
eval { $db->initialize };
like $@, qr/history mismatch/, 'detect migration edits';
my $damaged = tempdir( CLEANUP => 1 );
open my $bad, ">", "$damaged/hbclient.db" or die $!;
print $bad "damaged" x 100;
close $bad;
my $invalid = HBClient::DB::Core->new( root => $damaged );
eval { $invalid->initialize };
like $@, qr/not a database/, "damaged database rejected";
is -s "$damaged/hbclient.db", 700, "damaged file preserved";
done_testing;
