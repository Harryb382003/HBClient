package HBClient::Injector::Domains;
use v5.40;
use common::sense;

use feature qw(signatures);

use HBClient::Torrent::Domains;

# Reuse the authority parsed by Announce. Only DNS names enter the registry.
sub inspect ( $class, $decoded, $observations ) {
  for my $md5 ( keys %$observations ) {
    my $outer    = $decoded->{$md5}{outer};
    my $metadata = ref $outer->{metadata} eq 'HASH' ? $outer->{metadata} : {};
    my $hosts    = $observations->{$md5}{hosts} //= {};
    for my $field (
                    [ 'COMMENT',     $outer->{comment} ],
                    [ 'COVER_URL',   $metadata->{'cover url'} ],
                    [ 'DESCRIPTION', $metadata->{description} ],
                    [ 'COVER_URL',   $outer->{'cover url'} ],
                    [ 'DESCRIPTION', $outer->{description} ] )
    {
      my ( $context, $value ) = @$field;
      unless ( defined $value && !ref $value ) { next; }

      # BBCode may contain hundreds of links. Never retain the path or query.
      while ( $value =~
        m{\bhttps?://([a-z0-9.-]+)(?::[0-9]{1,5})?(?=[/?#\s<>"'\[\]()]|\z)}iag )
      {
        my $host = lc $1;
        $host =~ s/\.\z//;
        ++$hosts->{$host}{$context};
      }
    }
    for my $host ( keys %$hosts ) {
      unless ( length( $host ) <= 253
        && $host =~ /[a-z]/
        && $host =~
/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*\z/
          )
      {
        delete $hosts->{$host};
      }
    }
  }
}

# last_seen records acquisition, never a cache hit or network liveness.
sub retain ( $class, $db, $observations ) {
  $class->_seed_metadata_rules( $db );
  my %seen;
  for my $entry ( values %$observations ) {
    for my $host ( keys %{$entry->{hosts}} ) { $seen{$host} = 1; }
  }
  unless ( keys %seen ) { return {}; }
  my $rows = $db->select(
                      table  => 'domains',
                      fields => [qw(domain_id hostname discovered_on last_seen)]
  );
  my %stored = map { lc( $_->{hostname} ) => $_ } @$rows;
  my $now    = time;
  my ( %changes, %ids );
  for my $host ( sort keys %seen ) {
    my $old = $stored{$host};
    if ( $old ) {
      $ids{$host} = $old->{domain_id};
      if ( defined $old->{last_seen} && $old->{last_seen} >= $now ) { next; }
      $changes{$host} = {
                         last_seen => $old->{discovered_on} > $now
                         ? $old->{discovered_on}
                         : $now};
    } else {
      $changes{$host} =
          {hostname => $host, discovered_on => $now, last_seen => $now};
    }
  }
  unless ( keys %changes ) { return \%ids; }
  my $report = $db->verified_batches(
    \%changes,
    validate => sub ( $key, $data ) { return undef; },
    write    => sub ( $key, $data ) {
      if ( exists $ids{$key} ) {
        my $identity = {domain_id => $ids{$key}};
        $db->update( table => 'domains', where => $identity, set => $data );
        return $identity;
      }
      return $db->insert( table => 'domains', records => [$data] )->[0];
    },
    read => sub ( $identities ) {
      my @numbers = map { $_->{domain_id} } values %$identities;
      my $saved = $db->select(
                     table  => 'domains',
                     fields => [qw(domain_id hostname discovered_on last_seen)],
                     where  => {domain_id => \@numbers} );
      return {map { lc( $_->{hostname} ) => $_ } @$saved};
    } );
  unless ( $report->{ok} && @{$report->{committed}} == keys %changes ) {
    die "Incomplete domain inventory\n";
  }
  for my $host ( keys %changes ) {
    $ids{$host} = $report->{identities}{$host}{domain_id};
  }
  return \%ids;
}

# The recognized announce endpoint identifies the owner. Never infer ownership
# from comment hosts. Existing decisions, including disabled rules, survive.
sub _seed_metadata_rules ( $class, $db ) {
  my $endpoints = $db->select(
                               table  => 'tracker_endpoints',
                               fields => [qw(tracker_id)],
                               where  => {hostname => 'tracker.empornium.sx'} );
  my %owners = map { $_->{tracker_id} => 1 }
      grep { defined $_->{tracker_id} } @$endpoints;
  unless ( keys %owners == 1 ) { return; }
  my ( $owner ) = keys %owners;
  my $tracker = $db->select(
                             table  => 'trackers',
                             fields => ['name'],
                             where  => {tracker_id => $owner} );
  unless ( $tracker->[0]{name} eq 'Empornium' ) { return; }
  my $website     = 'empornium.sx';
  my $preferred   = 'hamsterimg.net';
  my $alternative = 'fapping.empornium.sx';
  my $unverified  = 'schlicking.empornium.sx';
  my @legacy      = qw(hamster.is jerking.empornium.ph);
  my @sites       = qw(empornium.is empornium.me);
  my $rows = $db->select(
            table  => 'domains',
            fields => [qw(domain_id hostname)],
            where  => {
              hostname => [
                $website, @sites, $preferred, $alternative, $unverified, @legacy
              ]
            } );
  my %ids = map { lc( $_->{hostname} ) => $_->{domain_id} } @$rows;
  my $rules = $db->select(
                           table  => 'domain_replacements',
                           fields => [qw(source_domain_id context)],
                           where  => {tracker_id => $owner} );
  my %decided = map { $_->{source_domain_id} => 1 }
      grep { $_->{context} eq 'METADATA' } @$rules;
  my $hosts = $db->select(
                           table  => 'tracker_imghosts',
                           fields => [qw(imghost_id role)],
                           where  => {tracker_id => $owner} );
  my %roles  = map  { $_->{imghost_id} => $_->{role} } @$hosts;
  my $chosen = grep { $_->{role} eq 'PREFERRED' } @$hosts;
  my %missing;

  # Preserve explicit decisions even if a preferred host later becomes unsafe.
  for my $host ( $preferred, $alternative, $unverified, @legacy ) {
    if ( exists $roles{$ids{$host}} ) { next; }
    my $role = 'HISTORICAL';
    if ( $host eq $preferred ) {
      $role = $chosen ? 'ALTERNATIVE' : 'PREFERRED';
    } elsif ( $host eq $alternative ) {
      $role = 'ALTERNATIVE';
    } elsif ( $host eq $unverified ) {
      $role = 'PENDING';
    }
    $missing{$host} = $role;
    $roles{$ids{$host}} = $role;
  }
  my @pending;
  my $blocks = HBClient::Torrent::Domains->new( $db, blocks_only => 1 );
  unless ( $blocks->blocked( $website ) ) {
    for my $host ( @sites ) {
      unless ( defined $ids{$host} && $decided{$ids{$host}} ) {
        push @pending, [ $host, $website, 'ANNOUNCE', 1 ];
      }
    }
  }
  if (   !$blocks->blocked( $preferred )
       && $roles{$ids{$preferred}} eq 'PREFERRED' )
  {
    for my $host ( @legacy ) {
      if ( $roles{$ids{$host}} eq 'HISTORICAL' && !$decided{$ids{$host}} ) {
        push @pending, [ $host, $preferred, 'METADATA', 0 ];
      }
    }
  }
  unless ( @pending || keys %missing ) { return; }
  $db->transaction(
    sub {
      my $now = time;
      for my $host ( sort keys %missing ) {
        $db->insert(
                  table   => 'tracker_imghosts',
                  records => [
                    {
                     tracker_id    => $owner,
                     imghost_id    => $ids{$host},
                     role          => $missing{$host},
                     discovered_on => $now,
                     confirmed_on => $missing{$host} eq 'PENDING' ? undef : $now
                    }
                  ] );
      }
      for my $rule ( @pending ) {
        my ( $source, $target, $origin, $subdomains ) = @$rule;
        for my $host ( $source, $target ) {
          $ids{$host} //= $db->insert(
                       table   => 'domains',
                       records => [ {hostname => $host, discovered_on => $now} ]
          )->[0]{domain_id};
        }
        $db->insert(
                     table   => 'domain_replacements',
                     records => [
                                  {
                                   source_domain_id   => $ids{$source},
                                   target_domain_id   => $ids{$target},
                                   scope              => 'TRACKER',
                                   tracker_id         => $owner,
                                   source_context     => $origin,
                                   context            => 'METADATA',
                                   include_subdomains => $subdomains,
                                   status             => 'CONFIRMED',
                                   discovered_on      => $now,
                                   confirmed_on       => $now}
                     ] );
      }
      return {ok => 1};
    } );
}
1;
