use v5.40;
use common::sense;
use feature qw(signatures);
use Test::More;
use JSON::PP;
use File::Temp qw(tempdir);
use HBClient::DB::Core;
use HBClient::Errors;

local $ENV{HOME} = tempdir( CLEANUP => 1 );

sub records ( $path ) {
  open my $input, '<:raw', $path or die $!;
  return map { decode_json( $_ ) } <$input>;
}

my $root = tempdir( CLEANUP => 1 );
my $errors;
$errors = HBClient::Errors->new(
       root     => $root,
       handlers => {
         retry_later => sub { return {action => 'defer'} },
         broken      => sub { die "password=SECRET" },
         recursive   =>
             sub( $event ) { return $errors->report( message => "recursive" ) },
       } );
my $db = HBClient::DB::Core->new( root => $root, errors => $errors );
eval { $db->initialize };
like $@, qr/Database missing/, 'original error propagates';
my @primary = records( "$root/logs/errors.log" );
is scalar @primary,       2,                      'one event and one outcome';
is $primary[0]{event_id}, $primary[1]{event_id},  'linked outcome';
is $primary[0]{code},     1003,                   'stable code';
is $primary[0]{context}{operation}, 'initialize', 'operation context';
like $primary[0]{source}, qr{DB/Core\.pm\z}, 'source captured';
ok -s "$root/DEV/errors.log",
    "registered condition without a handler reaches DEV";
my $preview = $errors->report( preview => 1, message => 'unexpected' );
ok !$preview->{logged} && !$preview->{handled}, 'preview has no side effects';
my $response = $errors->report(
                                condition => 'retry_later',
                                message   => 'busy',
                                scope     => 'TASK',
                                severity  => 'WARNING' );
is $response->{action},   'defer',   'custom disposition';
is $response->{scope},    'TASK',    'scope';
is $response->{severity}, 'WARNING', 'severity';
my $fallback = $errors->report(
                                condition => 'broken',
                                message   => 'https://localhost/SECRET',
                                cause     => 'password=SECRET' );
is $fallback->{dispatch}, 'generic', 'handler failure routed to DEV';
my @reports = records( "$root/DEV/errors.log" );
is scalar @reports,        3, 'missing, partial and failed handlers recorded';
is $reports[-1]{event_id}, $fallback->{event_id}, 'diagnostic linked';
ok @{$reports[-1]{stack}}, 'call stack';
unlike encode_json( [ @reports, records( "$root/logs/errors.log" ) ] ),
    qr/SECRET/, 'secrets removed';

for ( 1 .. 100 ) {
  $errors->report( message => 'unknown fault', operation => 'test' );
}
@reports = records( "$root/DEV/errors.log" );
is scalar @reports,           5,  'first and hundredth occurrences sampled';
is $reports[-1]{occurrences}, 99, 'counts exclude previous sample';
SKIP: {
  skip "Developer viewer excluded from release", 1
      unless -f "DEV/bin/hbc-errors";
  open my $report, '-|', $^X, 'DEV/bin/hbc-errors', $root or die $!;
  like scalar <$report>, qr/^\s*1\s+100 /,
      'DEV report ranks repeated error first';
  close $report;
}

my $recursive = $errors->report( condition => 'recursive', message => 'outer' );
like $recursive->{handler_error}, qr/Recursive error/,
    'recursive dispatch stops';
delete $errors->{handlers}{recursive};
my $rotate = tempdir( CLEANUP => 1 );
my $small  = HBClient::Errors->new( root => $rotate, max_bytes => 512 );
for ( 1 .. 4 ) {
  $small->report( message => 'test', condition => 'database_closed' );
}
ok -s "$rotate/logs/errors.log.1", 'rotation';
my $blocked = tempdir( CLEANUP => 1 );
symlink $root, "$blocked/logs" or die $!;
my $warning = '';
{
  local *STDERR;
  open STDERR, '>', \$warning or die $!;
  eval { HBClient::DB::Core->new( root => $blocked )->initialize };
  like $@, qr/Database missing/, 'logging failure preserves exception';
}
like $warning, qr/primary log failed/, 'stderr fallback';
ok !-e "$root/errors.log", 'refuse symlinked logs';

my $bad = tempdir( CLEANUP => 1 );
open my $sql, '>', "$bad/0001_failure.sql" or die $!;
print $sql "INSERT INTO nonexistent VALUES(1);";
close $sql;
my $profile = tempdir( CLEANUP => 1 );
{
  no warnings 'redefine';
  my $rollback = DBI::db->can( 'rollback' );

  # Release SQLite resources before simulating a driver reporting failure.
  local *DBI::db::rollback =
      sub { $rollback->( $_[0] ); die "simulated rollback failure\n" };
  eval {
    HBClient::DB::Core->new( root => $profile, migrations => $bad )
        ->initialize( create => 1 );
  };
  like $@, qr/nonexistent/, 'rollback exception cannot replace SQL failure';
}
my @failures = records( "$profile/logs/errors.log" );
is $failures[0]{condition}, 'rollback_failed', 'secondary recorded';
like $failures[0]{context}{cause}, qr/nonexistent/, 'primary cause preserved';
is $failures[2]{dispatch}, 'generic', 'unknown SQL failure reaches DEV';
my $other    = tempdir( CLEANUP => 1 );
my $separate = HBClient::Errors->new( root => $other );
$separate->report( condition => 'database_closed', message => 'isolated' );
my @isolated = records( "$other/logs/errors.log" );
is scalar @isolated, 2, 'separate profile has independent log';
my @other_reports = records( "$other/DEV/errors.log" );
is scalar @other_reports, 1, "only own diagnostic";
my $backup_db = HBClient::DB::Core->new( root => $other );
$backup_db->initialize( create => 1 );

open my $blocker, '>', "$other/backups" or die $!;
close $blocker;
eval { $backup_db->backup };
like $@, qr/Backup directory/, 'failed backup propagated';
@isolated = records( "$other/logs/errors.log" );
is $isolated[-2]{condition}, 'backup_failed', 'failed backup classified';
is $backup_db->verify->{schema_version}, 12,  'database still usable';
$backup_db->close;
done_testing;
