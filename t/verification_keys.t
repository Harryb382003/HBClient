use v5.40;
use common::sense;

use feature    qw(signatures);
use File::Temp qw(tempdir);
use JSON::PP   qw(decode_json);
use Test::More;

use HBClient::DB::Core;

local $ENV{HOME} = tempdir( CLEANUP => 1 );

my $root = tempdir( CLEANUP => 1 );
my $db   = HBClient::DB::Core->new( root => $root );
$db->initialize( create => 1 );
my $dbh = $db->{dbh};
my $ih  = 'a' x 40;
my $insert =
    'INSERT INTO torrent_occurrences(ih,source,discovered_on) VALUES(?,?,1)';
$db->transaction(
  sub {
    $dbh->do( $insert, undef, $ih, 'existing' );
    $dbh->do( 'INSERT INTO torrents(ih,discovered_on) VALUES(?,1)', undef,
              $ih );
    for my $index ( 0, 1 ) {
      $dbh->do(
q{INSERT INTO torrent_files(ih,file_index,path,filename,path_components,length) VALUES (?,?,?,?,x'6c313a6165',0)},
        undef, $ih, $index, "$index", "$index" );
    }
    return {ok => 1};
  } );

# The failed attempt allocates two numbers. SQLite can reuse the first
# on retry. Nothing from the rolled-back attempt can identify a commit.
my @attempts;
my $validate = sub ( $token, $row ) { return undef; };
my $writer   = sub ( $token, $row ) {
  return
      $db->insert(
                   table   => 'torrent_occurrences',
                   records => [
                     {
                      ih     => $ih,
                      source => $token eq 'first' ? 'mismatch' : $row->{source},
                      discovered_on => 1}
                   ]
  )->[0];
};
my $reader = sub ( $identities ) {
  my %rows;
  push @attempts, $identities;
  for my $token ( keys %$identities ) {
    $rows{$token} = $db->select(
                                 table  => 'torrent_occurrences',
                                 fields => ['source'],
                                 where  => $identities->{$token}
    )->[0];
  }
  return \%rows;
};
my $result = $db->verified_batch(
                    {first => {source => 'skip'}, second => {source => 'keep'}},
                    validate => $validate,
                    write    => $writer,
                    read     => $reader );
is_deeply $result->{committed}, ['second'], 'retry keeps survivor';
isnt $attempts[0]{second}{hbid}, $attempts[1]{second}{hbid},
    'retry generated a different hbid';
is_deeply $result->{identities}, $attempts[1], 'only committed ids returned';
is_deeply $dbh->selectcol_arrayref(
                       'SELECT source FROM torrent_occurrences ORDER BY hbid' ),
    [qw(existing keep)], 'other occurrence untouched';

my $hbid = $result->{identities}{second}{hbid};
$result = $db->verified_batch(
  {$hbid => {source => 'updated'}},
  validate => $validate,
  write    => sub ( $id, $row ) {
    return
        $db->update(
                     table => 'torrent_occurrences',
                     where => {hbid => $id},
                     set   => $row );
  },
  read => $reader );
is_deeply $result->{committed}, ["$hbid"], 'numeric token accepted';

# Same ih, independent composite keys. A zero component is valid.
my %slots = ( alpha => 0, beta => 1 );
my $composite = $db->verified_batch(
  {alpha => {length => 17}, beta => {length => 11}},
  validate => $validate,
  write    => sub ( $token, $row ) {
    my $index = $slots{$token};
    $dbh->do( 'UPDATE torrent_files SET length=? WHERE ih=? AND file_index=?',
              undef, $index ? $row->{length} : 99,
              $ih,   $index );
    return {ih => $ih, file_index => $index};
  },
  read => sub ( $ids ) {
    my %rows;
    for my $token ( keys %$ids ) {
      $rows{$token} =
          $dbh->selectrow_hashref(
                 'SELECT length FROM torrent_files WHERE ih=? AND file_index=?',
                 undef, @{$ids->{$token}}{qw(ih file_index)} );
    }
    return \%rows;
  } );
is_deeply $composite->{identities}, {beta => {ih => $ih, file_index => 1}},
    'composite key survives';
is_deeply $dbh->selectcol_arrayref(
            'SELECT length FROM torrent_files ORDER BY file_index' ), [ 0, 11 ],
    'only correct row committed';
open my $log, '<', "$root/DEV/errors.log" or die $!;
my @entries = map { decode_json( $_ ) } <$log>;
close $log;
is $entries[0]{context}{hbid}, $attempts[0]{first}{hbid},
    'generated key diagnostic';
is $entries[1]{context}{file_index}, 0,   'zero survives diagnostic';
is $entries[1]{context}{ih},         $ih, 'composite diagnostic';

# One submitted dataset can cover multiple tables. A child mismatch
# rejects every change in that dataset, including the parent update.
my $group = $db->verified_batch(
  {group => {name => 'temporary', files => [ 1, 2 ]}},
  validate => $validate,
  write    => sub ( $token, $row ) {
    $dbh->do( 'UPDATE torrents SET name=? WHERE ih=?',
              undef, $row->{name}, $ih );
    $dbh->do( 'UPDATE torrent_files SET length=1 WHERE ih=?', undef, $ih );
    return {ih => $ih};
  },
  read => sub ( $ids ) {
    my $id = $ids->{group}{ih};
    return {
          group => {
            name =>
                scalar $dbh->selectrow_array(
                                         'SELECT name FROM torrents WHERE ih=?',
                                         undef, $id
                ),
            files =>
                $dbh->selectcol_arrayref(
              'SELECT length FROM torrent_files WHERE ih=? ORDER BY file_index',
              undef, $id
                )
          }};
  } );
like $group->{rejected}{group}, qr/files\[1\]/,
    'nested difference identifies failing child';
is $dbh->selectrow_array( 'SELECT name FROM torrents' ), undef,
    'parent rolled back';
is_deeply $dbh->selectcol_arrayref(
            'SELECT length FROM torrent_files ORDER BY file_index' ), [ 0, 11 ],
    'all siblings rolled back';
eval { $db->verified_batch( {}, write => $writer, read => $reader ) };
like $@, qr/validate/, 'no implicit validator';
for my $bad ( 1, undef, {}, {hbid => undef} ) {
  eval {
    $db->verified_batch(
                         {private_token => {}},
                         validate => $validate,
                         write    => sub { return $bad },
                         read     => $reader );
  };
  like $@, qr/nonempty record identity/, 'no implicit identifier';
}
my %report;
eval {
  $db->verified_batches(
                         {a => {source => 'safe'}, b => {source => 'rollback'}},
                         validate => $validate,
                         write    => $writer,
                         read     => sub { die "read failure\n" },
                         report   => \%report );
};
like $@, qr/read failure/, 'reader exception aborts';
is_deeply $report{identities}, {}, 'no generated ids leaked after exception';
$db->close;
done_testing;
