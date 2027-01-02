package HBClient::Injector::Announce;
use v5.40;
use common::sense;

use feature qw(signatures);
use Socket  qw(AF_INET6 inet_pton);

use HBClient::Credentials;
use HBClient::Torrent::Domains;

my @identity = qw(scheme hostname port path_template);

# Only explicitly reviewed announce hosts belong here. Never match a suffix.
my %recognized = (
                   'tracker.beload.org'     => 'BeLoad',
                   'tracker.empornium.sx'   => 'Empornium',
                   'tracker.happyfappy.net' => 'HappyFappy',
                   'tracker.happyfappy.org' => 'HappyFappy',
                   'pornbay.org'            => 'PornBay',
                   'tracker.pornbay.wtf'    => 'PornBay', );
my %messages = (
    tracker_source_conflict  => 'info.source differs from announce ownership',
    unknown_tracker_endpoint => 'Confirm endpoint ownership before association',
    unknown_credential_format =>
        'Possible authentication data in an unfamiliar location',
    missing_tracker_port    => 'UDP endpoint has no explicit port',
    malformed_announce_path => 'Unexpected announce path or malformed endpoint',
    announce_path_contamination => 'Invisible character in announce path',
    quarantined_endpoint        => 'Lost domain or disabled endpoint excluded',
    credential_unavailable      => 'Assigned credential has no available value',
    tracker_credential_conflict =>
        'Competing credential candidate requires review',
    trackerless_occurrence => 'No supported tracker found during inspection', );
my %ports = ( http => 80, https => 443, wss => 443 );

# Persist reviewed ownership and credential choices before preparing relationships.
sub assign ( $class, $db, $inspection ) {
  my ( %entries, %candidates, %assigned );
  for my $observation ( values %{$inspection->{observations}} ) {
    for my $entry ( @{$observation->{entries}} ) {
      unless ( defined $entry->{endpoint_id} ) { next; }
      if     ( $entry->{historical} || defined $entry->{recognized_name} ) {
        $entries{$entry->{endpoint_id}} = $entry;
      }
      if (
        defined $entry->{candidate_id}
        && ( defined $entry->{tracker_id} || defined $entry->{recognized_name} )
          )
      {
        push @{$candidates{$entry->{candidate_id}}}, $entry;
      }
    }
  }
  unless ( keys %entries || keys %candidates ) { return; }
  $db->transaction(
    sub {
      my ( %defaults, %existing, %ids, %credentials );
      for my $row (
                    @{
                      $db->select(
                                table  => 'trackers',
                                fields => [qw(tracker_id default_credential_id)]
                      )} )
      {
        $defaults{$row->{tracker_id}} = $row->{default_credential_id};
      }
      for my $row (
                    @{
                      $db->select( table  => 'tracker_credentials',
                                   fields => [qw(tracker_id credential_id)] )} )
      {
        $existing{$row->{tracker_id}}{$row->{credential_id}} = 1;
      }
      for my $id ( sort { $a <=> $b } keys %entries ) {
        my $entry = $entries{$id};
        my %set;
        if ( $entry->{historical} ) { $set{status} = 'QUARANTINED'; }
        else {
          my $name  = $entry->{recognized_name};
          my $owner = $entry->{tracker_id} // $ids{$name};
          unless ( defined $owner ) {
            $owner = $ids{$name} =
                $db->insert(
                             table   => 'trackers',
                             records => [
                               {
                                name        => $name,
                                development => ( $name eq 'HBServer' ? 1 : 0 ),
                                discovered_on => time}
                             ]
            )->[0]{tracker_id};
          }
          $set{tracker_id} = $owner;
          $assigned{$id} = $owner;
        }
        $db->update(
                     table => 'tracker_endpoints',
                     where => {endpoint_id => $id},
                     set   => \%set );
      }

      # Keep every distinct candidate. A conflict must survive a later scan
      # where only one of the competing files happens to be online.
      for my $number ( sort { $a <=> $b } keys %candidates ) {
        my $entry = $candidates{$number}[0];
        my $owner = $entry->{tracker_id} // $assigned{$entry->{endpoint_id}};
        my $id =
            $entry->{credential_id}
            // HBClient::Credentials->store( $db, $owner, 'passkey',
                             $inspection->{credentials}->candidate( $number ) );
        $existing{$owner}{$id}    = 1;
        $credentials{$owner}{$id} = 1;
        for my $item ( @{$candidates{$number}} ) {
          $item->{credential_id} = $id;
          $item->{tracker_id}    = $owner;
        }
      }
      for my $owner ( keys %credentials ) {
        if ( defined $defaults{$owner} || keys %{$existing{$owner}} != 1 ) {
          next;
        }
        my ( $id ) = keys %{$credentials{$owner}};
        $db->update(
                     table => 'trackers',
                     where => {tracker_id            => $owner},
                     set   => {default_credential_id => $id} );
      }
      return {ok => 1};
    } );
}

# An inspection supplies evidence only. No network, assignments or keeper edits.
sub inspect ( $class, $db, $errors, $decoded, $groups ) {
  my ( %owners, %names );
  my ( %observations, %traps, %known, %defaults, %pending );
  my $result = {observations => \%observations};
  unless ( keys %$decoded ) { return $result; }
  my $domains     = HBClient::Torrent::Domains->new( $db, blocks_only => 1 );
  my $credentials = HBClient::Credentials->new( $db );
  $result->{credentials} = $credentials;
  for my $row (
                @{
                  $db->select(
                      table  => 'tracker_endpoints',
                      fields => [ @identity, qw(endpoint_id tracker_id status) ]
                  )} )
  {
    $known{join "\0", map { $_ // "" } @$row{@identity}} = $row;
  }
  for my $row (
           @{
             $db->select(
               table  => 'trackers',
               fields => [qw(tracker_id name development default_credential_id)]
             )} )
  {
    push @{$owners{$row->{development}}{$row->{name}}}, $row->{tracker_id};
    $names{$row->{tracker_id}}    = $row->{name};
    $defaults{$row->{tracker_id}} = $row->{default_credential_id};
  }
  my %overrides;
  for my $row (
                @{
                  $db->select( table  => 'torrent_trackers',
                               fields => [qw(ih tracker_id credential_id)] )} )
  {
    if ( defined $row->{credential_id} ) {
      $overrides{$row->{tracker_id}}{$row->{ih}} = $row->{credential_id};
    }
  }
  for my $md5 ( sort keys %$decoded ) {
    my ( $ih, $outer ) = @{$decoded->{$md5}}{qw(ih outer)};
    my $copies = $groups->{$ih}{$md5};
    unless ( $copies && @$copies ) { next; }
    my @positions;

    my $reason = 'missing';
    if ( exists $outer->{announce} || exists $outer->{'announce-list'} ) {
      $reason = 'empty';
    }
    if ( exists $outer->{announce} ) {
      push @positions, [ 'announce', 0, 0, $outer->{announce} ];
    }
    if ( exists $outer->{'announce-list'} ) {
      my $tiers = $outer->{'announce-list'};
      unless ( ref $tiers eq 'ARRAY' ) { $tiers = [undef]; }
      my $tier = 0;
      for my $urls ( @$tiers ) {
        ++$tier;
        unless ( ref $urls eq 'ARRAY' && @$urls ) { $urls = [undef]; }
        my $position = 0;
        for my $url ( @$urls ) {
          push @positions, [ 'announce-list', $tier, ++$position, $url ];
        }
      }
    }
    my $inspection = $observations{$md5} = {entries => [], status => 'PENDING'};
    my %reported;
    my $trap = sub ( $condition, $key, $entry ) {
      $entry->{condition} = $condition;
      my $group = "$condition\0$key";
      if ( $reported{$group}++ ) { return; }
      _record( \%traps, $group, $condition, $entry, $md5, $ih,
               scalar @$copies );
    };
    my $recognized = 0;
    for my $item ( @positions ) {
      my ( $field, $tier, $position, $url ) = @$item;
      my $entry = {
                   field    => $field,
                   tier     => $tier,
                   position => $position,
                   status   => 'UNRECOGNIZED'};
      push @{$inspection->{entries}}, $entry;
      if ( defined $url && !ref $url && !length $url ) {
        $entry->{status} = 'EMPTY';
        next;
      }
      $reason = 'malformed';

      # Only classify the original bytes. Never guess a port, lowercase
      # the path, or remove a pasted character to make an endpoint usable.
      unless (    defined $url
               && !ref $url
               && $url =~ m{\A(https?|udp|wss)://([^/?#]*)(.*)\z}is )
      {
        $trap->( 'malformed_announce_path', $md5, $entry );
        next;
      }
      my ( $scheme, $authority, $path ) = ( lc $1, $2, $3 );
      if ( $authority =~ /@/ ) {
        $trap->( 'unknown_credential_format', $md5, $entry );
        next;
      }
      unless (
           $authority =~ /\A(\[[0-9a-f:]+\]|[a-z0-9.-]+)(?::([0-9]{1,5}))?\z/i )
      {
        $trap->( 'malformed_announce_path', $md5, $entry );
        next;
      }
      my ( $host, $port ) = ( lc $1, $2 );
      $port //= $ports{$scheme};
      $host =~ s/\.\z//;

      # Keep hostname evidence even when operation is blocked.
      my $context = $field eq 'announce' ? 'ANNOUNCE' : 'ANNOUNCE_LIST';
      ++$inspection->{hosts}{$host}{$context};
      if ( $domains->blocked( $host ) ) {
        $entry->{status} = 'QUARANTINED';
        $reason = 'blocked';
        $trap->( 'quarantined_endpoint', $host, $entry );
        next;
      }
      if (
           ( defined $port && ( $port < 1 || $port > 65535 ) )
           || (
                $host =~ /^\[/
                ? !inet_pton( AF_INET6, substr( $host, 1, -1 ) )
                : $host !~ /\A[a-z0-9-]+(?:\.[a-z0-9-]+)*\z/ ) )
      {
        $trap->( 'malformed_announce_path', "$scheme/$host", $entry );
        next;
      }
      my $destination = join '/', $scheme, $host, $port // '';
      if ( $path =~ /[?#]/ ) {
        $trap->( 'unknown_credential_format', $destination, $entry );
        next;
      }
      if ( $path =~
/[\x00-\x20\x7f]|\xE2\x80[\x8B-\x8D]|\xEF\xBB\xBF|[\x{200B}-\x{200D}\x{FEFF}]/
          )
      {
        $trap->( 'announce_path_contamination', $destination, $entry );
        next;
      }
      my $token;
      if ( $path =~ m{\A/([a-zA-Z0-9]{32})/announce(/?)\z} ) {
        $token = $1;
        $path  = '/{passkey}/announce' . $2;
      } elsif ( $path eq '' ) {
        $path = '/';
      } elsif (    $path !~ m{\A/(?:announce(?:\.php)?/?)?\z}
                && $path !~ m{\A/forums/tracker:[0-9]{2}/announce\.php\z} )
      {
        my $condition =
            $path =~
m{(?:\A/[^/]+/announce(?:\.php)?/?\z|\A/announce(?:\.php)?/[^/]+/?\z)}i
            ? 'unknown_credential_format'
            : 'malformed_announce_path';
        $trap->( $condition, $destination, $entry );
        next;
      }
      @$entry{@identity} =
          ( $scheme, $host, defined $port ? 0 + $port : undef, $path );
      my $key      = join "\0", map { $_ // "" } @$entry{@identity};
      my $endpoint = $known{$key} // {};
      my $tracker  = $endpoint->{tracker_id};
      @$entry{qw(endpoint_id tracker_id)} =
          @$endpoint{qw(endpoint_id tracker_id)};
      if ( $host eq 'torrents.empornium.me' ) {
        $entry->{historical} = 1;
        $entry->{status}     = 'QUARANTINED';
        $reason              = 'blocked';
        $trap->( 'quarantined_endpoint', $key, $entry );
        next;
      }
      if ( ( $endpoint->{status} // '' ) =~ /\A(?:RETIRED|QUARANTINED)\z/ ) {
        $entry->{status} = 'QUARANTINED';
        $reason = 'blocked';
        $trap->( 'quarantined_endpoint', $key, $entry );
        next;
      }
      unless ( defined $port ) {
        $trap->( 'missing_tracker_port', $key, $entry );
        next;
      }
      $entry->{status} = 'PENDING';
      my $name = defined $tracker ? $names{$tracker} : $recognized{$host};

 # Other services can share loopback. Only our exact fixture endpoint qualifies.
      my $development = 0;
      if (    !defined $tracker
           && $host eq '127.0.0.1'
           && $scheme eq 'http'
           && $port == 34000
           && $path eq '/announce' )
      {
        $name        = 'HBServer';
        $development = 1;
      }
      if ( !defined $tracker && defined $name && $scheme =~ /\Ahttps?\z/ ) {
        my $matches = $owners{$development}{$name} // [];
        if ( @$matches == 1 ) {
          $tracker = $entry->{tracker_id} = $matches->[0];
        }
        if ( @$matches <= 1 ) { $entry->{recognized_name} = $name; }
      }
      unless ( defined $tracker || defined $entry->{recognized_name} ) {
        unless ( defined $entry->{endpoint_id} ) {
          $trap->( 'unknown_tracker_endpoint', $key, $entry );
        }
      } elsif (    ( $decoded->{$md5}{info_source} // '' ) eq 'Emp'
                && defined $name
                && $name ne 'Empornium' )
      {
        _record( \%traps, "source/$ih/$name", 'tracker_source_conflict',
                 $entry, $md5, $ih, scalar @$copies );
      }
      if ( $scheme eq 'wss' ) {
        $entry->{status} = 'UNSUPPORTED';
        $reason = 'unsupported';
        next;
      }
      if ( defined $token ) {
        my $owner = $tracker // $entry->{recognized_name} // "pending:$key";
        my ( $candidate, $id ) = $credentials->capture( $owner, $token );
        $entry->{candidate_id} = $candidate;
        my $expected =
            defined $tracker
            ? ( $overrides{$tracker}{$ih} // $defaults{$tracker} )
            : undef;
        if ( defined $id ) { $entry->{credential_id} = $id; }
        if ( defined $expected && !$credentials->available( $expected ) ) {
          $entry->{status} = 'UNAVAILABLE';
          $trap->( 'credential_unavailable', $expected, $entry );
        } elsif ( defined $expected && ( !defined $id || $id != $expected ) ) {
          $entry->{status} = 'CONFLICT';
          $trap->( 'tracker_credential_conflict', "$owner/$candidate", $entry );
        } elsif ( !defined $expected ) {
          push @{$pending{$owner}{$candidate}},
              [ $entry, $md5, $ih, scalar @$copies ];
        }
      }
      ++$recognized;

    }
    unless ( $recognized ) {
      $inspection->{reason} = $reason;
    }
  }

  # Without an assigned credential there is no winner by scan order.
  for my $owner ( keys %pending ) {
    my $set = $pending{$owner};
    unless ( keys %$set > 1 ) { next; }
    for my $candidate ( keys %$set ) {
      my %seen;
      for my $item ( @{$set->{$candidate}} ) {
        my ( $entry, $md5, $ih, $count ) = @$item;
        $entry->{status} = 'CONFLICT';
        if ( $seen{$md5}++ ) { next; }
        _record( \%traps, "conflict/$owner/$candidate",
                 'tracker_credential_conflict', $entry, $md5, $ih, $count );
      }
    }
  }

  # Re-evaluate after all competing candidates have been marked, including
  # repeated positions within the same announce list.
  for my $inspection ( values %observations ) {
    unless ( grep { $_->{status} eq 'PENDING' } @{$inspection->{entries}} ) {
      $inspection->{status} = 'QUARANTINED';
    }
  }

  # Quarantine belongs to each copy. Report absence only when every
  # variant in this scan was inspected and none had a recognized endpoint.
  # Missing credentials and conflicts have their own diagnostics.
  for my $ih ( keys %$groups ) {
    my $variants = $groups->{$ih};
    my @digests  = sort keys %$variants;
    unless ( @digests ) { next; }
    if (
        grep { !exists $observations{$_} || !defined $observations{$_}{reason} }
        @digests )
    {
      next;
    }
    my $count = 0;
    for my $digest ( @digests ) { $count += @{$variants->{$digest}}; }
    _record( \%traps, "trackerless/$ih", 'trackerless_occurrence', {},
             $digests[0], $ih, $count );
  }

  # One notice per group, including the first example and total physical copies.
  for my $event ( values %traps ) {
    my $example = delete $event->{example};
    my $ids     = delete $event->{identities};
    $errors->report(
      %$event,
      identity_count => scalar( keys %$ids ),
      severity       => 'NOTICE',
      scope          => 'TORRENT',

      # A digest followed by /announce resembles a private URL.
      # Use structured delimiters so redaction preserves identity.
      variant => $event->{condition} eq 'trackerless_occurrence'
      ? $event->{ih}
      : join( '|',
              $event->{md5},
              $example->{field}    // 'none',
              $example->{tier}     // 0,
              $example->{position} // 0 ),
      operation => 'announce acquisition',
      message   => $messages{$event->{condition}},
      map { $_ => $example->{$_} }
          qw(field tier position endpoint_id tracker_id credential_id) );
  }
  return $result;
}

# Reconcile shared endpoints before allocating occurrence IDs. Only the
# credential-free template crosses this boundary. IDs are published after
# verification so rolled-back IDs cannot be reused on retry.
sub retain ( $class, $db, $inspection ) {
  my ( %new, %references );
  my $now = time;
  for my $observation ( values %{$inspection->{observations}} ) {
    for my $entry ( @{$observation->{entries}} ) {
      if ( defined $entry->{endpoint_id} || !defined $entry->{path_template} ) {
        next;
      }
      my $key = join "\0", map { $_ // '' } @$entry{@identity};
      push @{$references{$key}}, $entry;
      $new{$key} //=
          {discovered_on => $now, map { $_ => $entry->{$_} } @identity};
    }
  }
  unless ( keys %new ) { return 0; }
  my $report = $db->verified_batches(
    \%new,
    validate => sub ( $key, $data ) { return undef; },
    write    => sub ( $key, $data ) {
      return $db->insert( table => 'tracker_endpoints', records => [$data] )
          ->[0];
    },
    read => sub ( $ids ) {
      my @numbers = map { $_->{endpoint_id} } values %$ids;
      my $rows = $db->select(
                         table  => 'tracker_endpoints',
                         fields => [ @identity, qw(discovered_on endpoint_id) ],
                         where  => {endpoint_id => \@numbers} );
      my %by_id = map { $_->{endpoint_id} => $_ } @$rows;
      return {map { $_ => $by_id{$ids->{$_}{endpoint_id}} } keys %$ids};
    } );
  unless ( $report->{ok} && @{$report->{committed}} == keys %new ) {
    die "Incomplete endpoint inventory\n";
  }
  for my $key ( keys %references ) {
    my $id = $report->{identities}{$key}{endpoint_id};
    unless ( defined $id ) { die "Missing verified endpoint ID\n"; }
    for my $entry ( @{$references{$key}} ) { $entry->{endpoint_id} = $id; }
  }
  return scalar keys %new;
}

sub _record ( $traps, $key, $condition, $entry, $md5, $ih, $count ) {
  my $event = $traps->{$key} //= {
                                  condition  => $condition,
                                  md5        => $md5,
                                  ih         => $ih,
                                  example    => $entry,
                                  identities => {}};
  $event->{identities}{$ih} = 1;
  $event->{copy_count} += $count;
}
1;
