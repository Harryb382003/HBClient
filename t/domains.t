use v5.40;
use common::sense;

use File::Copy qw(copy);
use File::Temp qw(tempdir);
use Test::More;
use feature qw(signatures);

use HBClient::DB::Core;
use HBClient::Torrent::Domains;

local $ENV{HOME} = tempdir( CLEANUP => 1 );
my $root = tempdir( CLEANUP => 1 );
my $old  = tempdir( CLEANUP => 1 );
for my $path ( glob 'share/migrations/*.sql' ) {
  if ( $path =~ /(?:001[5-9]|0020)_/ ) { next; }
  copy( $path, $old ) or die $!;
}
my $previous = HBClient::DB::Core->new( root => $root, migrations => $old );
$previous->db_create;
my $ih = 'a' x 40;
$previous->transaction(
  sub {
    my $h = $previous->{dbh};
    $h->do( 'INSERT INTO torrent_occurrences(ih,discovered_on) VALUES (?,1)',
            undef, $ih );
    $h->do( 'INSERT INTO torrents(ih,discovered_on) VALUES (?,1)', undef, $ih );
    $h->do(
        "INSERT INTO trackers(name,discovered_on) VALUES ('One',1),('Two',1)" );
    $h->do(
'INSERT INTO torrent_trackers(ih,tracker_id,discovered_on) VALUES (?,1,1),(?,2,1)',
      undef, $ih, $ih );
    return {ok => 1};
  } );
$previous->close;
my $db = HBClient::DB::Core->new( root => $root );
is $db->initialize->{schema_version}, 20, 'upgrade populated v14';
my $h      = $db->{dbh};
my $insert = sub ( $table, $row ) {
  return $db->insert( table => $table, records => [$row] )->[0];
};
my $domain = sub ( $host, $status = 'ACTIVE' ) {
  return
      $insert->(
                 'domains',
                 {hostname => $host, status => $status, discovered_on => 10}
  )->{domain_id};
};
my $reject = sub ( $table, $row, $label ) {
  my $out = eval { $insert->( $table, $row ) };
  ok !$out && $@, $label;
};
my $a     = $domain->( 'old.example', 'LOST' );
my $b     = $domain->( 'new.example' );
my $c     = $domain->( 'next.example' );
my $d     = $domain->( 'images.other.example' );
my $e     = $domain->( 'images.old.example' );
my $guard = HBClient::Torrent::Domains->new( $db );
ok $guard->blocked( 'Tracker.Empornium.IS.' ),
    'migration preserves confirmed block';
ok $guard->blocked( 'images.OLD.example' ),
    'active child cannot override block';
ok !$guard->blocked( 'notold.example' ),    'label boundary';
ok !$guard->blocked( 'old.example.other' ), 'unrelated suffix';

for my $name (
               '',                        'OLD.EXAMPLE',
               '-bad.example',            'bad-.example',
               'a..b',                    'host.',
               'a:80',                    'a/b',
               'a?x',                     'a#x',
               'a@b',                     'a b',
               '127.0.0.1',               "a\0b",
               ( 'a' x 64 ) . '.example', join( '.', ( 'a' x 63 ) x 4 ) )
{
  $reject->(
             'domains',
             {hostname => $name, discovered_on => 1},
             'invalid or duplicate host' );
}
for my $bad ( {status => 'MISSING'}, {last_seen => 0},
              {status_changed_on => 0} )
{
  $reject->(
             'domains',
             {hostname => 'valid.example', discovered_on => 1, %$bad},
             'disposition or chronology' );
}
my %rule = (
             source_domain_id   => $a,
             target_domain_id   => $b,
             source_context     => 'ANNOUNCE',
             context            => 'METADATA',
             scope              => 'TORRENT',
             relationship_id    => 1,
             include_subdomains => 1,
             discovered_on      => 10,
             status             => 'CONFIRMED',
             confirmed_on       => 11 );
my $table = 'domain_replacements';
my $first = $insert->( $table, {%rule} )->{replacement_id};
ok $first, 'confirmed downward rule';
my %global  = ( %rule,   relationship_id => undef,     scope      => 'GLOBAL' );
my %tracker = ( %global, scope           => 'TRACKER', tracker_id => 1 );
for my $row ( \%global, \%tracker ) {
  ok $insert->( $table, $row ), 'explicit broader scope';
  $reject->(
             $table,
             {%$row, target_domain_id => $c},
             'single confirmed destination per scope' );
}
ok $insert->( $table, {%rule, relationship_id => 2} ),
    'independent tracker on same ih';
for my $bad (
              {target_domain_id   => $c, include_subdomains => 1},
              {target_domain_id   => $a},
              {source_domain_id   => 999},
              {target_domain_id   => 999},
              {relationship_id    => 999},
              {relationship_id    => undef},
              {tracker_id         => 1},
              {scope              => 'GLOBAL'},
              {scope              => 'TRACKER'},
              {status             => 'INVALID'},
              {source_context     => 'INVALID'},
              {context            => 'INVALID'},
              {scope              => 'INVALID'},
              {include_subdomains => 2},
              {confirmed_on       => undef},
              {confirmed_on       => 9},
              {last_applied       => 10},
              {context            => 'ANNOUNCE', include_subdomains => 1},
              {
               context            => 'ANNOUNCE',
               source_context     => 'COMMENT',
               include_subdomains => 0
              },
              {context => 'COMMENT', target_domain_id => $e},
              {
               context          => 'COMMENT',
               target_domain_id => $a,
               source_domain_id => $b
              } )
{
  $reject->(
             $table,
             {%rule, include_subdomains => 0, %$bad},
             'reject invalid replacement: ' . join( ',', sort keys %$bad ) );
}
my %scope    = ( relationship_id => 1, tracker_id => 1, context => 'COMMENT' );
my $resolver = HBClient::Torrent::Domains->new( $db );
my $resolved =
    $resolver->resolve_url( 'https://www.old.example/torrents.php?id=123',
                            %scope );
is $resolved->{replacement_id}, $first,
    'relationship before tracker and global';
is $resolved->{url}, 'https://www.new.example/torrents.php?id=123',
    'replace just hostname on lost host';
is $resolver->resolve( 'image.old.example', %scope, context => 'COVER_URL' )
    ->{replacement}, 'image.new.example', 'downward authority';
is $resolver->resolve( 'www.old.example', %scope, context => 'ANNOUNCE_LIST' )
    ->{disposition}, 'BLOCKED', 'metadata never redirects announces';
is $resolver->resolve( 'unrelatedold.example', %scope )->{disposition},
    'UNCHANGED', 'complete DNS label only';

for my $url (
              'https://user@old.example/torrents.php?id=123',
              'https://old.example/torrents.php?id=123&key=private',
              'text https://old.example/torrents.php?id=123' )
{
  is $resolver->resolve_url( $url, %scope )->{disposition}, 'DEFERRED',
      'avoid unreviewed URL structures';
}
$domain->( 'image.new.example', 'QUARANTINED' );
$insert->(
           $table,
           {
            %rule,
            context      => 'COMMENT',
            status       => 'REJECTED',
            confirmed_on => undef
           } );
$resolver = HBClient::Torrent::Domains->new( $db );
is $resolver->resolve( 'image.old.example', %scope, context => 'COVER_URL' )
    ->{disposition}, 'BLOCKED', 'recheck derived destination';
is $resolver->resolve( 'www.old.example', %scope )->{disposition}, 'REJECTED',
    'specific rejection overrides broader authority';
is $resolver->resolve(
                       'www.old.example', %scope,
                       relationship_id => 2,
                       tracker_id      => 2
)->{disposition}, 'RESOLVED', 'other relationship independent';
my $suggestion = $insert->(
                            $table,
                            {
                             %rule,
                             context            => 'ANNOUNCE',
                             source_context     => 'COMMENT',
                             include_subdomains => 0,
                             status             => 'PROPOSED',
                             confirmed_on       => undef
                            }
)->{replacement_id};
ok $suggestion, 'upward suggestion has no authority';
my $update = sub ( $id, $set ) {
  $db->update(
               table => $table,
               where => {replacement_id => $id},
               set   => $set );
};
eval { $update->( $suggestion, {status => 'CONFIRMED', confirmed_on => 12} ) };
ok $@, 'cannot promote metadata to announce authority';
$update->( $suggestion, {status       => 'REJECTED'} );
$update->( $first,      {last_applied => 13} );
my %edge = (
             %global,
             source_domain_id   => $b,
             target_domain_id   => $c,
             context            => 'COMMENT',
             include_subdomains => 0 );
$insert->( $table, {%edge} );
$insert->( $table, {%edge, source_domain_id => $c, target_domain_id => $d} );
my %reverse = ( %edge, source_domain_id => $d, target_domain_id => $b );
$reject->( $table, {%reverse}, 'three-hop cycle' );
my $pending = $insert->(
                         $table,
                         {
                          %reverse,
                          status       => 'PROPOSED',
                          confirmed_on => undef
                         }
)->{replacement_id};
eval { $update->( $pending, {status => 'CONFIRMED', confirmed_on => 13} ) };
ok $@, 'cycle on activation';
ok $insert->( $table, {%reverse, context => 'DESCRIPTION'} ),
    'unrelated context is independent';
my $parent = $domain->( 'other.example', 'QUARANTINED' );
my $status = sub {
  return
      $h->selectrow_array(
'SELECT status FROM domain_replacements WHERE source_domain_id=? AND target_domain_id=?',
    undef, $c, $d );
};
is $status->(), 'DISABLED', 'new parent block disables existing rule';
$reject->(
           $table,
           {%edge, source_domain_id => $c, target_domain_id => $d},
           'blocked child cannot be reconfirmed' );
$db->update(
             table => 'domains',
             where => {domain_id => $b},
             set   => {status    => 'LOST', status_changed_on => 20} );
is $h->selectrow_array(
"SELECT count(*) FROM domain_replacements WHERE target_domain_id=? AND status='CONFIRMED'",
  undef,
  $b
    ),
    0, 'loss revokes confirmed destinations';
eval { $h->do( 'DELETE FROM domains WHERE domain_id=?', undef, $a ) };
like $@, qr/constraint/i, 'referenced domains retained';
is scalar @{$h->selectall_arrayref( 'PRAGMA foreign_key_check' )}, 0,
    'foreign keys intact';

# Both a suffix rule and a host-only rule may cover the very same host.
my $origin = $domain->( 'start.test' );
my $middle = $domain->( 'middle.test' );
my $final  = $domain->( 'final.test' );
$insert->(
           $table,
           {
            %global,
            source_domain_id => $origin,
            target_domain_id => $middle
           } );
$insert->(
           $table,
           {%global, source_domain_id => $middle, target_domain_id => $final} );
$resolver = HBClient::Torrent::Domains->new( $db );
is $resolver->resolve( 'www.start.test', %scope )->{replacement},
    'www.final.test', 'confirmed chain preserves prefix';
$insert->(
           $table,
           {
            %global,
            source_domain_id   => $origin,
            target_domain_id   => $c,
            include_subdomains => 0
           } );
$resolver = HBClient::Torrent::Domains->new( $db );
is $resolver->resolve( 'start.test', %scope )->{disposition}, 'AMBIGUOUS',
    'equally specific conflicting targets deferred';
is $resolver->resolve( 'www.start.test', %scope )->{replacement},
    'www.final.test', 'exact-only rule cannot redirect child';
$db->close;
done_testing;
