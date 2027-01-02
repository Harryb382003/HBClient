package HBClient::Injector::Local;
use v5.40;
use common::sense;

use Digest::MD5 qw(md5_hex);
use feature     qw(signatures);
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);

use HBClient::Injector::Announce;
use HBClient::Injector::Batch;
use HBClient::Injector::Domains;
use HBClient::Injector::Tags;
use HBClient::Source::Local;
use HBClient::Torrent::Bencode;

my @stat_fields = qw(inode size mtime ctime);
my @fields = (
  qw(hbid ih md5 volume_uuid path announce_inspected_on domain_inspected_on tag_inspected_on),
  @stat_fields );

sub new ( $class, %options ) {
  my ( $db, $errors ) = @options{qw(db errors)};
  unless ( $db && $errors ) { die "Expected database and error handler\n"; }
  return
      bless {
             db     => $db,
             errors => $errors,
             batch  =>
                 HBClient::Injector::Batch->new(
                                                 config => $options{config},
                                                 errors => $errors
                 )
      }, $class;
}

# Classification only. No keeper choice or authorization to dispose of a
# file follows from a matching digest, even on a writable volume.
sub compare ( $self, $scan, %options ) {

  # Planning a keeper is independent of discarding duplicate inventory rows.
  my $cleanup = $options{cleanup} // {};
  unless ( ref $cleanup eq 'HASH' ) {
    die "Expected explicit cleanup options\n";
  }
  my $deduplicate = $cleanup->{deduplicate} // 0;
  unless ( !ref $deduplicate && $deduplicate =~ /\A[01]\z/ ) {
    die "Invalid deduplication option\n";
  }
  my $db = $self->{db};
  my (
       %locations, %digest, %known,    %ambiguous,  %groups,
       %changes,   %issues, %variants, %variant_ih, %decoded );
  my %counts = map { $_ => 0 }
      qw(unchanged hashed decoded duplicates failed unexpected_encodings variant_occurrences variant_decode_us);
  my ( %inspected, %writable, %existing );
  my $inventory =
      $db->select( table => 'torrent_occurrences', fields => \@fields );
  for my $old ( @$inventory ) {
    my ( $ih, $md5 ) = @$old{qw(ih md5)};
    $known{$ih} = 1;
    if ( defined $old->{volume_uuid} && defined $old->{path} ) {
      $locations{uc $old->{volume_uuid}}{$old->{path}} = $old;
    }
    unless ( defined $md5 ) { next; }
    if     ( exists $digest{$md5} && $digest{$md5} ne $ih ) {
      $ambiguous{$md5} = 1;
    }
    if (    defined $old->{announce_inspected_on}
         && defined $old->{domain_inspected_on}
         && defined $old->{tag_inspected_on} )
    {
      $inspected{$md5} //= $old->{hbid};
    }
    $digest{$md5} = $ih;
  }
  my %seen;
  my $now = time;
  for my $path ( sort keys %{$scan->{files}} ) {
    my $file = $scan->{files}{$path};
    my ( $uuid, $relative, $mode ) = @$file{qw(volume_uuid path permission)};
    unless (    defined $uuid
             && defined $relative
             && defined $mode
             && $mode =~ /\A(?:include|readonly)\z/ )
    {
      next;
    }
    if ( $seen{$uuid}{$relative}++ ) { next; }
    my $old = $locations{$uuid}{$relative};
    my $md5;
    my $ih;
    my $condition = 'torrent_acquisition_failed';
    my $unchanged =
           $old
        && defined $old->{md5}
        && !grep { !defined $old->{$_} || $old->{$_} ne $file->{$_} }
        @stat_fields;
    my $ok = eval {
      my $bytes;
      if ( $unchanged ) {
        ++$counts{unchanged};
        $md5 = $old->{md5};
      } else {
        $bytes = HBClient::Source::Local->acquire( $path, $file );
        $md5   = md5_hex( $bytes );
        ++$counts{hashed};
      }
      if ( $ambiguous{$md5} ) {
        $condition = 'ambiguous_md5';
        die "Multiple identities for one fingerprint\n";
      }
      $ih = $digest{$md5};

      # Backfill older profiles once, even if their stat fingerprint matches.
      if (
           !defined $ih
           || ( ( $options{inspect_known} || !exists $inspected{$md5} )
                && !exists $decoded{$md5} ) )
      {
        unless ( defined $bytes ) {
          $bytes = HBClient::Source::Local->acquire( $path, $file );
          ++$counts{hashed};
          unless ( md5_hex( $bytes ) eq $md5 ) {
            die "Fingerprint changed during inspection\n";
          }
        }
        ++$counts{decoded};
        my $start = clock_gettime( CLOCK_MONOTONIC );
        my $meta =
            HBClient::Torrent::Bencode->decode( $bytes, mode => 'shallow' );
        my $elapsed =
            int( 1_000_000 * ( clock_gettime( CLOCK_MONOTONIC ) - $start ) );
        unless ( $meta->{ok} ) {
          $condition = 'torrent_decode_failed';
          die "$meta->{problem}\n";
        }
        my $previous = $ih;
        $ih = $meta->{ih};
        if ( defined $previous && $previous ne $ih ) {
          die "Stored identity mismatch\n";
        }

        # Inspect once per decoded representation. Keep raw declarations
        # out of diagnostics and never transcode the original metadata.
        if ( exists $meta->{outer}{encoding} ) {
          my $encoding = $meta->{outer}{encoding};
          unless (    defined $encoding
                   && !ref $encoding
                   && $encoding =~ /\AUTF-?8\z/ia )
          {
            ++$counts{unexpected_encodings};
            my $variant = 'non-UTF-8 declaration';
            if ( ref $encoding || !defined $encoding || !length $encoding ) {
              $variant = 'malformed declaration';
            }
            $self->{errors}->report(
                         condition => 'unexpected_encoding',
                         severity  => 'NOTICE',
                         scope     => 'TORRENT',
                         operation => 'local acquisition',
                         field     => 'encoding',
                         variant   => $variant,
                         message => 'Unexpected top-level encoding declaration',
                         ih      => $ih,
                         md5     => $md5,
                         uuid    => $uuid );
          }
        }
        if ( !defined $previous && ( $known{$ih} || exists $groups{$ih} ) ) {
          $variants{$md5}  = 1;
          $variant_ih{$ih} = 1;
          $counts{variant_decode_us} += $elapsed;
          $self->{errors}->report(
                  condition => 'known_ih_unrecognized_md5',
                  severity  => 'NOTICE',
                  scope     => 'TORRENT',
                  operation => 'local acquisition',
                  variant   => 'new metadata fingerprint',
                  message => 'Previously observed ih with a new whole-file MD5',
                  ih      => $ih,
                  md5     => $md5,
                  uuid    => $uuid,
                  decode_us => $elapsed );
        }
        $decoded{$md5} = $meta;
        $digest{$md5}  = $ih;
      }

      # Replacing a path with a different torrent cannot reassign its hbid.
      if ( $old && $old->{ih} ne $ih ) {
        $condition = 'occurrence_identity_changed';
        die "Location now has a different ih\n";
      }
      1;
    };
    unless ( $ok ) {
      my $reason = $@;
      ++$counts{failed};
      $issues{$path} = $condition;
      $self->{errors}->report(
                               condition => $condition,
                               scope     => 'TORRENT',
                               operation => 'local acquisition',
                               message   => $reason,
                               uuid      => $uuid,
                               ih        => $ih,
                               md5       => $md5,
                               path      => $path );
      next;
    }
    my $members = $groups{$ih}{$md5} //= [];
    if ( @$members ) { ++$counts{duplicates}; }
    push @$members, $path;
    if ( $variants{$md5} ) { ++$counts{variant_occurrences}; }

    # Only explicit deduplication limits new writable locations to one per
    # digest. Prefer an existing path over a newly discovered earlier name.
    if ( $deduplicate && $mode eq 'include' && $old ) { $existing{$md5} = 1; }
    if (    $unchanged
         && defined $old->{announce_inspected_on}
         && defined $old->{domain_inspected_on}
         && defined $old->{tag_inspected_on}
         && !$options{inspect_known} )
    {
      next;
    }
    my $row = {
               ih                    => $ih,
               md5                   => $md5,
               volume_uuid           => $uuid,
               path                  => $relative,
               last_seen             => $now,
               announce_inspected_on => $now,
               domain_inspected_on   => $now,
               tag_inspected_on      => $now,
               map { $_ => $file->{$_} } @stat_fields};
    if   ( $old ) { $row->{hbid}          = $old->{hbid}; }
    else          { $row->{discovered_on} = $now; $row->{source} = 'local'; }
    unless ( $known{$ih} ) {
      $changes{$ih}{torrent} = {ih => $ih, discovered_on => $now};
    }
    if ( $deduplicate && $mode eq 'include' && !$old ) {
      $writable{$md5} //= $row;
    } else {
      push @{$changes{$ih}{occurrences}}, $row;
    }
  }
  for my $md5 ( sort keys %writable ) {
    if ( $existing{$md5} ) { next; }
    my $row = $writable{$md5};
    push @{$changes{$row->{ih}}{occurrences}}, $row;
  }
  my $inspection =
      HBClient::Injector::Announce->inspect( $db, $self->{errors}, \%decoded,
                                             \%groups );
  HBClient::Injector::Domains->inspect( \%decoded,
                                        $inspection->{observations} );
  $counts{announce_inspections} = scalar keys %{$inspection->{observations}};
  $counts{variant_md5}          = scalar keys %variants;
  $counts{variant_ih}           = scalar keys %variant_ih;
  $counts{identities}           = scalar keys %groups;
  return {
          inspected  => \%inspected,
          inspection => $inspection,
          groups     => \%groups,
          changes    => \%changes,
          decoded    => \%decoded,
          issues     => \%issues,
          counts     => \%counts};
}

# Endpoint IDs are shared. Occurrence IDs and their ordered positions are
# allocated and verified together inside each ih's rollback boundary.
sub retain ( $self, $result ) {
  my $db         = $self->{db};
  my $changes    = $result->{changes};
  my $inspection = $result->{inspection};
  $result->{counts}{endpoints_inserted} =
      HBClient::Injector::Announce->retain( $db, $inspection );
  HBClient::Injector::Announce->assign( $db, $inspection );
  my $domain_ids =
      HBClient::Injector::Domains->retain( $db, $inspection->{observations} );
  my ( %owner, %linked );
  for my $row (
                @{
                  $db->select(
                       table  => 'tracker_endpoints',
                       fields => [qw(endpoint_id tracker_id status port scheme)]
                  )} )
  {
    if (    defined $row->{tracker_id}
         && defined $row->{port}
         && $row->{scheme} ne 'wss'
         && $row->{status} !~ /^(RETIRED|QUARANTINED)$/ )
    {
      $owner{$row->{endpoint_id}} = $row->{tracker_id};
    }
  }
  for my $row (
                @{
                  $db->select( table  => 'torrent_trackers',
                               fields => [qw(ih tracker_id relationship_id)] )}
      )
  {
    if ( defined $row->{tracker_id} ) {
      $linked{$row->{ih}}{$row->{tracker_id}} = $row->{relationship_id};
    }
  }

  # Rediscovery refreshes only the observation time. Never replace a user's
  # operational order or the outcome of an earlier communication attempt.
  my %observed;
  if ( keys %$changes && keys %linked ) {
    for my $row (
         @{
           $db->select(
             table  => 'torrent_tracker_endpoints',
             fields => [qw(relationship_id endpoint_id discovered_on last_seen)]
           )} )
    {
      $observed{$row->{relationship_id}}{$row->{endpoint_id}} =
          $row->{last_seen} // $row->{discovered_on};
    }
  }
  my @position = qw(field tier position endpoint_id);
  my ( %required, %stored );
  for my $data ( values %$changes ) {
    for my $row ( @{$data->{occurrences}} ) {
      if     ( defined $row->{hbid} ) { $required{$row->{hbid}} = 1; }
      unless ( exists $inspection->{observations}{$row->{md5}} ) {
        my $source = $result->{inspected}{$row->{md5}};
        unless ( defined $source ) { die "Missing announce inspection\n"; }
        $required{$source} = 1;
      }
    }
  }

  # A new byte-identical copy can inherit positions without reading the file
  # again. Snapshot these before changing any previously inspected occurrence.
  my $prior = $db->select(
                           table  => 'torrent_announces',
                           fields => [ 'hbid', @position ],
                           where  => {hbid => [ keys %required ]} );
  my @domain_fields = qw(hbid domain_id context reference_count);
  my $previous_domains = $db->select(
                                      table  => 'torrent_domains',
                                      fields => \@domain_fields,
                                      where  => {hbid => [ keys %required ]} );
  my %cached;
  for my $entry ( @$previous_domains ) {
    push @{$cached{delete $entry->{hbid}}}, $entry;
  }
  for my $entry ( @$prior ) { push @{$stored{$entry->{hbid}}}, $entry; }
  for my $data  ( values %$changes ) {
    my $index = 0;
    my ( @links, @domains );
    for my $row ( @{$data->{occurrences}} ) {
      my $md5         = $row->{md5};
      my $observation = $inspection->{observations}{$md5};
      my $entries =
            $observation
          ? $observation->{entries}
          : ( $stored{$result->{inspected}{$md5}} // [] );
      for my $entry ( @$entries ) {
        unless ( defined $entry->{endpoint_id} ) { next; }
        push @links,
            {
             occurrence_index => $index,
             map { $_ => $entry->{$_} } @position};
      }
      if ( $observation ) {
        my $hosts = $observation->{hosts};
        for my $host (
                       sort { $domain_ids->{$a} <=> $domain_ids->{$b} }
                       keys %$hosts )
        {
          for my $context ( sort keys %{$hosts->{$host}} ) {
            push @domains,
                {
                 occurrence_index => $index,
                 domain_id        => $domain_ids->{$host},
                 context          => $context,
                 reference_count  => $hosts->{$host}{$context}};
          }
        }
      } else {
        for my $entry ( @{$cached{$result->{inspected}{$md5}} // []} ) {
          push @domains, {occurrence_index => $index, %$entry};
        }
      }
      ++$index;
    }
    $data->{domains}   = \@domains;
    $data->{announces} = \@links;

    # Keep all independent tracker relationships, even across identical copies.
    my $ih = $data->{occurrences}[0]{ih};
    my ( %needed, %seen );
    my $now = time;
    for my $link ( @links ) {
      my $endpoint = $link->{endpoint_id};
      my $tracker  = $owner{$endpoint};
      unless ( defined $tracker && !$seen{$endpoint}++ ) { next; }
      my $relationship = $linked{$ih}{$tracker};
      my $prior_time =
          defined $relationship ? $observed{$relationship}{$endpoint} : undef;
      if ( defined $prior_time && $prior_time >= $now ) { next; }
      my $association = {
                         tracker_id  => $tracker,
                         endpoint_id => $endpoint,
                         last_seen   => $now};
      unless ( defined $prior_time ) {
        $association->{discovered_on} = $now;
        $association->{status}        = 'PENDING';
      }
      push @{$data->{tracker_endpoints}}, $association;
      unless ( defined $relationship ) {
        $needed{$tracker} = 1;
      }
    }
    if ( keys %needed ) {
      $data->{tracker_relationships} = [
        map {
          {
           ih            => $ih,
           tracker_id    => $_,
           discovered_on => time,
           status        => 'PENDING'}
        } sort { $a <=> $b } keys %needed ];
    }
  }
  HBClient::Injector::Tags->prepare( $db, $self->{errors}, $result );
  my %cost = map { $_ => $self->{batch}->required_operations( $changes->{$_} ) }
      keys %$changes;
  my $plan = $self->{batch}->plan( \%cost );
  $result->{counts}{injection_batches} = scalar @{$plan->{batches}};
  my $total = 0;
  my $write = sub ( $ih, $data ) {
    my @ids;
    my @new;
    for my $row ( @{$data->{occurrences}} ) {
      if ( defined $row->{hbid} ) {
        my $id = delete $row->{hbid};
        delete $row->{ih};
        $db->update(
                     table => 'torrent_occurrences',
                     where => {hbid => $id},
                     set   => $row );
        push @ids, $id;
      } else {
        push @new, $row;
        push @ids, undef;
      }
    }
    if ( @new ) {
      my $inserted =
          $db->insert( table => 'torrent_occurrences', records => \@new );
      my $index = 0;
      for my $id ( @ids ) {
        unless ( defined $id ) { $id = $inserted->[ $index++ ]{hbid}; }
      }
    }
    if ( $data->{torrent} ) {
      $db->insert( table => 'torrents', records => [ $data->{torrent} ] );
    }
    my ( %previous, @insert );
    for my $id ( @ids ) {
      for my $entry ( @{$stored{$id} // []} ) {
        $previous{$id}{"$entry->{tier}/$entry->{position}"} = $entry;
      }
    }
    for my $link ( @{$data->{announces}} ) {
      my $id  = $ids[ delete $link->{occurrence_index} ];
      my $old = delete $previous{$id}{"$link->{tier}/$link->{position}"};
      unless ( $old ) { push @insert, {hbid => $id, %$link}; next; }
      if     ( $old->{endpoint_id} != $link->{endpoint_id} ) {
        $db->update(
                     table => 'torrent_announces',
                     where => {
                               hbid => $id,
                               map { $_ => $link->{$_} } qw(field tier position)
                     },
                     set => {endpoint_id => $link->{endpoint_id}} );
      }
    }
    if ( @insert ) {
      $db->insert( table => 'torrent_announces', records => \@insert );
    }
    for my $id ( keys %previous ) {
      if ( keys %{$previous{$id}} ) {
        $db->prune_announces( $id, [ values %{$previous{$id}} ] );
      }
    }

    # Reconcile only inspected occurrences. Rebuild the delta on each retry.
    my ( %stale, @added );
    for my $id ( @ids ) {
      for my $old ( @{$cached{$id} // []} ) {
        $stale{$id}{"$old->{domain_id}/$old->{context}"} = $old;
      }
    }
    for my $entry ( @{$data->{domains}} ) {
      my $id  = $ids[ delete $entry->{occurrence_index} ];
      my $old = delete $stale{$id}{"$entry->{domain_id}/$entry->{context}"};
      unless ( $old ) { push @added, {hbid => $id, %$entry}; next; }
      if     ( $old->{reference_count} != $entry->{reference_count} ) {
        my $count = delete $entry->{reference_count};
        $db->update(
                     table => 'torrent_domains',
                     where => {hbid            => $id, %$entry},
                     set   => {reference_count => $count} );
      }
    }
    if ( @added ) {
      $db->insert( table => 'torrent_domains', records => \@added );
    }
    for my $id ( keys %stale ) {
      if ( keys %{$stale{$id}} ) {
        $db->prune_domains( $id, [ values %{$stale{$id}} ] );
      }
    }
    my $relationships = [];
    if ( $data->{tracker_relationships} ) {
      $relationships = $db->insert( table   => 'torrent_trackers',
                                    records => $data->{tracker_relationships} );
    }

    # Resolve generated parent IDs inside this attempt. A retry may receive
    # different IDs, so never publish them into the pre-batch lookup.
    my %parents = %{$linked{$ih} // {}};
    for my $index ( 0 .. $#$relationships ) {
      my $tracker = $data->{tracker_relationships}[$index]{tracker_id};
      $parents{$tracker} = $relationships->[$index]{relationship_id};
    }
    my ( @keys, @new_links );
    for my $entry ( @{$data->{tracker_endpoints} // []} ) {
      my $parent = $parents{$entry->{tracker_id}};
      my $key =
          {relationship_id => $parent, endpoint_id => $entry->{endpoint_id}};
      push @keys, $key;
      if ( exists $entry->{discovered_on} ) {
        push @new_links, {%$entry, relationship_id => $parent};
      } else {
        $db->update(
                     table => 'torrent_tracker_endpoints',
                     where => $key,
                     set   => {last_seen => $entry->{last_seen}} );
      }
    }
    if ( @new_links ) {
      $db->insert( table   => 'torrent_tracker_endpoints',
                   records => \@new_links );
    }
    my $tag_keys = [];
    if ( $data->{tags} ) {
      $tag_keys =
          $db->insert( table => 'torrent_tags', records => $data->{tags} );
    }
    return {
            tags          => $tag_keys,
            ih            => $ih,
            hbids         => \@ids,
            relationships => $relationships,
            associations  => \@keys};
  };
  my $read = sub ( $identities ) {
    my @ids = map { @{$_->{hbids}} } values %$identities;
    my $rows = $db->select(
                      table  => 'torrent_occurrences',
                      fields => [ @fields, qw(last_seen discovered_on source) ],
                      where  => {hbid => \@ids} );
    my %by_id = map { $_->{hbid} => $_ } @$rows;
    my $torrents = $db->select(
                                table  => 'torrents',
                                fields => [qw(ih discovered_on)],
                                where  => {ih => [ keys %$identities ]} );
    my $links = $db->select(
                             table  => 'torrent_announces',
                             fields => [ 'hbid', @position ],
                             where  => {hbid => \@ids} );
    my $references = $db->select(
                                  table  => 'torrent_domains',
                                  fields => \@domain_fields,
                                  where  => {hbid => \@ids} );
    my %domains_by_id;
    for my $entry ( @$references ) {
      push @{$domains_by_id{delete $entry->{hbid}}}, $entry;
    }
    my %ordered;
    for my $link ( @$links ) { push @{$ordered{delete $link->{hbid}}}, $link; }
    my @relationships = map {
      map { $_->{relationship_id} }
          @{$_->{relationships}}
    } values %$identities;
    my $saved = $db->select(
             table  => 'torrent_trackers',
             fields => [qw(relationship_id ih tracker_id discovered_on status)],
             where  => {relationship_id => \@relationships} );
    my %relationships = map { $_->{relationship_id} => $_ } @$saved;
    my ( %parents, %associations );

    for my $identity ( values %$identities ) {
      for my $key ( @{$identity->{associations}} ) {
        $parents{$key->{relationship_id}} = 1;
      }
    }
    my $entries = $db->select(
      table  => 'torrent_tracker_endpoints',
      fields => [
        qw(relationship_id tracker_id endpoint_id discovered_on last_seen status)
      ],
      where => {relationship_id => [ keys %parents ]} );
    for my $entry ( @$entries ) {
      $associations{$entry->{relationship_id}}{$entry->{endpoint_id}} = $entry;
    }
    my %actual = map { $_->{ih} => {torrent => $_} } @$torrents;

    my @tagged = grep { @{$identities->{$_}{tags}} } keys %$identities;
    if ( @tagged ) {
      my $rows = $db->select(
                            table  => 'torrent_tags',
                            fields => [qw(ih tag_id source status assigned_on)],
                            where  => {ih => \@tagged} );
      my %saved;
      for my $row ( @$rows ) { $saved{$row->{ih}}{$row->{tag_id}} = $row; }
      for my $ih  ( @tagged ) {
        $actual{$ih}{tags} =
            [ map { $saved{$ih}{$_->{tag_id}} } @{$identities->{$ih}{tags}} ];
      }
    }
    for my $ih ( keys %$identities ) {
      my $ids = $identities->{$ih}{relationships};
      if ( @$ids ) {
        $actual{$ih}{tracker_relationships} =
            [ map { $relationships{$_->{relationship_id}} } @$ids ];
      }
      my $keys = $identities->{$ih}{associations};
      if ( @$keys ) {
        $actual{$ih}{tracker_endpoints} =
            [ map { $associations{$_->{relationship_id}}{$_->{endpoint_id}} }
              @$keys ];
      }
      my ( @announces, @domains );
      my $index = 0;
      for my $id ( @{$identities->{$ih}{hbids}} ) {
        for my $entry ( @{$domains_by_id{$id} // []} ) {
          push @domains, {occurrence_index => $index, %$entry};
        }
        for my $entry ( @{$ordered{$id} // []} ) {
          push @announces, {occurrence_index => $index, %$entry};
        }
        ++$index;
      }
      $actual{$ih}{domains}   = \@domains;
      $actual{$ih}{announces} = \@announces;
      $actual{$ih}{occurrences} =
          [ map { $by_id{$_} } @{$identities->{$ih}{hbids}} ];
    }
    return \%actual;
  };
  for my $batch ( @{$plan->{batches}} ) {
    my %datasets = map { $_ => $changes->{$_} } @{$batch->{keys}};
    my $report = $db->verified_batch(
                               \%datasets,
                               validate => sub ( $ih, $data ) { return undef; },
                               write    => $write,
                               read     => $read );
    unless ( $report->{ok} && @{$report->{committed}} == keys %datasets ) {
      die "Incomplete occurrence retention\n";
    }
    for my $ih ( @{$report->{committed}} ) {
      $total += @{$datasets{$ih}{occurrences}};
    }
  }
  return $total;
}
1;
