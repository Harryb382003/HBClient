use v5.40;
use common::sense;

use File::Copy qw(copy);
use File::Temp qw(tempdir);
use Test::More;

use HBClient::Credentials;
use HBClient::DB::Core;
use HBClient::Errors;
use HBClient::Log;

local $ENV{HOME} = tempdir( CLEANUP => 1 );
my $root   = tempdir( CLEANUP => 1 );
my $legacy = tempdir( CLEANUP => 1 );
for my $path ( glob 'share/migrations/00*.sql' ) {
  if ( $path =~ m{/00(?:0[1-9]|10)_} ) { copy( $path, $legacy ) or die $!; }
}
my $old = HBClient::DB::Core->new( root => $root, migrations => $legacy );
$old->db_create;
my $ih = 'd' x 40;
$old->transaction(
  sub {
    my $dbh = $old->{dbh};
    $dbh->do( 'INSERT INTO torrent_occurrences(ih,discovered_on) VALUES (?,1)',
              undef, $ih );
    $dbh->do( 'INSERT INTO torrents(ih,discovered_on) VALUES (?,1)',
              undef, $ih );
    $dbh->do( "INSERT INTO trackers(name,discovered_on) VALUES ('Example',1)" );
    $dbh->do(
"INSERT INTO tracker_credentials(tracker_id,credential_type,secret_ref,discovered_on) VALUES(1,'passkey','old-default',1),(1,'passkey','old-override',1)"
    );
    $dbh->do( 'UPDATE trackers SET default_credential_id=1' );
    $dbh->do(
'INSERT INTO torrent_trackers(ih,tracker_id,credential_id,discovered_on) VALUES (?,1,2,1)',
      undef, $ih );
    return {ok => 1};
  } );
$old->close;
chmod 0644, "$root/hbclient.db" or die $!;
my $db = HBClient::DB::Core->new( root => $root );
is $db->initialize->{schema_version}, 15, 'upgrade populated v10';
is( ( stat "$root/hbclient.db" )[2] & 0777, 0600, 'private database' );
is_deeply $db->{dbh}->selectall_arrayref(
'SELECT default_credential_id,credential_id FROM trackers JOIN torrent_trackers USING(tracker_id)'
), [ [ 1, 2 ] ], 'preserve both assignments';
my $credentials = 'HBClient::Credentials';
my $marker      = 'SyntheticOnly9x';
my $value       = $marker . '-?p=5&quote=' . "'";
$credentials->replace( $db, 1, 1, $value );
is $credentials->effective_value( $db, 1 ), undef,
    'unresolved override never uses reference or falls back';
$credentials->replace( $db, 1, 2, $marker . '-second' );
is $credentials->effective_value( $db, 1 ), $marker . '-second',
    'replacement usable';
$db->update(
             table => 'torrent_trackers',
             where => {relationship_id => 1},
             set   => {credential_id   => undef} );
is $credentials->effective_value( $db, 1 ), $value, 'exact default value';
is $db->{dbh}->selectrow_array(
     'SELECT credential_value FROM tracker_credentials WHERE credential_id=1' ),
    $value, 'plaintext stored';
is_deeply $db->{dbh}->selectall_arrayref( 'PRAGMA foreign_key_check' ), [],
    'assignments intact';
my $stderr = '';
{
  local *STDERR;
  open STDERR, '>', \$stderr or die $!;
  for my $bad (
    sub { $credentials->store( $db, 1,  'passkey', $value ) },
    sub { $credentials->store( $db, 99, 'token',   $value ) },
    sub { $credentials->replace( $db, 2, 1, $value ) },
    sub { $credentials->replace( $db, 1, 1, "$value\n" ) },
    sub { $credentials->replace( $db, 1, 1, '' ) },
    sub {
      $db->select( table  => 'tracker_credentials',
                   fields => ['credential_value'] );
    },
    sub {
      $db->update(
                   table => 'tracker_credentials',
                   where => {credential_id    => 1},
                   set   => {credential_value => $value} );
    } )
  {
    eval { $bad->() };
    ok $@ && index( "$@", $marker ) < 0, 'failure without secret in exception';
  }
  my $errors = HBClient::Errors->new(
            root      => $root,
            max_bytes => 1,
            handlers => {bad_handler => sub { die "credential_value=$value\n" }}
  );
  $errors->report(
                   condition => 'bad_handler',
                   message   => "https://tracker.example/$value/announce",
                   credential_value => $value,
                   cause            => "passkey=$value" );
  $errors->report(
                   condition => 'credential_failure',
                   message   => "credential_value => '$value'",
                   variant   => "token=$value" );
  my $context = [ {credential_value => $value} ];
  HBClient::Log->new( root => $root )->write_record(
                                           'logs/test.log',
                                           {
                                            context => $context,
                                            message => "credential_value=$value"
                                           } );
  ok $context->[0]{credential_value} eq $value,
      'redaction leaves caller data intact';
  HBClient::Log->new->write_record( 'logs/errors.log',
                                    {message => "credential_value=$value"} );
}
ok length( $stderr ) && index( $stderr, $marker ) < 0,
    'fallback stderr redacted';
for my $path (
  qw(logs/errors.log logs/errors.log.1 DEV/errors.log DEV/errors.log.1 logs/test.log)
    )
{
  open my $fh, '<:raw', "$root/$path" or die "$path: $!";
  local $/;
  my $contents = <$fh>;
  ok length( $contents ) && index( $contents, $marker ) < 0,
      "no plaintext in $path";
}
is $credentials->effective_value( $db, 1 ), $value,
    'failed writes did not change credential';
my $backup = $db->backup;
is( ( stat $backup )[2] & 0777,         0600, 'private backup' );
is( ( stat "$root/backups" )[2] & 0777, 0700, 'private backup directory' );
$db->close;
my $restored = HBClient::DB::Core->new( root => tempdir( CLEANUP => 1 ) );
$restored->db_restore( $backup );
is $credentials->effective_value( $restored, 1 ), $value,
    'backup restores credential';
$restored->close;
done_testing;
