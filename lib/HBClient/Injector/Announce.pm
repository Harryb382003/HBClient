package HBClient::Injector::Announce;
use v5.40;
use common::sense;

use feature qw(signatures);
use Socket  qw(AF_INET6 inet_pton);

use HBClient::Credentials;
use HBClient::Torrent::Domains;

my @identity = qw(scheme hostname port path_template);
my %messages = (
    unknown_tracker_endpoint => 'Confirm endpoint ownership before association',
    unknown_credential_format =>
        'Unrecognized announce structure or credential placement',
    quarantined_endpoint        => 'Lost domain or disabled endpoint excluded',
    credential_unavailable      => 'Assigned credential has no available value',
    tracker_credential_conflict =>
        'Competing credential candidate requires review',
    trackerless_occurrence => 'No supported tracker found during inspection', );
my %ports = ( http => 80, https => 443, wss => 443 );

# An inspection supplies evidence only. No network, assignments or keeper edits.
sub inspect ( $class, $db, $errors, $decoded, $groups ) {
  my ( %observations, %traps, %known, %defaults, %pending );
  my $result = {observations => \%observations};
  unless ( keys %$decoded ) { return $result; }
  my $credentials = HBClient::Credentials->new( $db );
  $result->{credentials} = $credentials;
  for my $row (
                @{
                  $db->select(
                      table  => 'tracker_endpoints',
                      fields => [ @identity, qw(endpoint_id tracker_id status) ]
                  )} )
  {
    $known{join "\0", @$row{@identity}} = $row;
  }
  for my $row (
                @{
                  $db->select( table  => 'trackers',
                               fields => [qw(tracker_id default_credential_id)]
                  )} )
  {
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

     # Reject userinfo, query credentials and fragments before making templates.
      unless ( defined $url
        && !ref $url
        && $url =~
m{\A(https?|udp|wss)://(\[[0-9a-f:]+\]|[a-z0-9.-]+)(?::([0-9]{1,5}))?([/?#][^\s]*)?\z}i
          )
      {
        $trap->( 'unknown_credential_format', "$md5/$field", $entry );
        next;
      }
      my ( $scheme, $host, $port, $path ) = ( lc $1, lc $2, $3, $4 // '' );
      $port //= $ports{$scheme};
      $host =~ s/\.\z//;
      if (
              !defined $port
           || $port < 1
           || $port > 65535
           || ( $host =~ /^\[/
                ? !inet_pton( AF_INET6, substr( $host, 1, -1 ) )
                : $host !~ /\A[a-z0-9-]+(?:\.[a-z0-9-]+)*\z/ ) )
      {
        $trap->( 'unknown_credential_format', "$md5/$field", $entry );
        next;
      }
      if ( HBClient::Torrent::Domains->lost( $host ) ) {
        $entry->{status} = 'QUARANTINED';
        $reason = 'blocked';
        $trap->( 'quarantined_endpoint', $host, $entry );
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
        $trap->( 'unknown_credential_format', "$scheme/$host/$port/$field",
                 $entry );
        next;
      }
      @$entry{@identity} = ( $scheme, $host, 0 + $port, $path );
      my $key      = join "\0", @$entry{@identity};
      my $endpoint = $known{$key} // {};
      my $tracker  = $endpoint->{tracker_id};
      @$entry{qw(endpoint_id tracker_id)} =
          @$endpoint{qw(endpoint_id tracker_id)};
      if ( ( $endpoint->{status} // '' ) =~ /\A(?:RETIRED|QUARANTINED)\z/ ) {
        $entry->{status} = 'QUARANTINED';
        $reason = 'blocked';
        $trap->( 'quarantined_endpoint', $key, $entry );
        next;
      }
      $entry->{status} = 'PENDING';
      unless ( defined $tracker ) {
        $trap->( 'unknown_tracker_endpoint', $key, $entry );
      }
      if ( $scheme eq 'wss' ) {
        $entry->{status} = 'UNSUPPORTED';
        $reason = 'unsupported';
        next;
      }
      if ( defined $token ) {
        my $owner = $tracker // "pending:$key";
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
      $trap->( 'trackerless_occurrence', "$ih/$reason", {} );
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

  # One notice per group, including the first example and total physical copies.
  for my $event ( values %traps ) {
    my $example = delete $event->{example};
    my $ids     = delete $event->{identities};
    $errors->report(
                %$event,
                identity_count => scalar( keys %$ids ),
                severity       => 'NOTICE',
                scope          => 'TORRENT',
                variant        => join( '/',
                                 $event->{md5},
                                 $example->{field}    // 'none',
                                 $example->{tier}     // 0,
                                 $example->{position} // 0 ),
                operation => 'announce acquisition',
                message   => $messages{$event->{condition}},
                map { $_ => $example->{$_} }
                    qw(field tier position endpoint_id tracker_id credential_id)
    );
  }
  return $result;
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
