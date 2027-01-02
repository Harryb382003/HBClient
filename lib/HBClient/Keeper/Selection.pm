package HBClient::Keeper::Selection;
use v5.40;
use common::sense;

use feature     qw(signatures);
use Storable    qw(nfreeze);
use Time::HiRes ();

use HBClient::Tags;
use HBClient::Torrent::Domains;

# Plan against a retained local scan. Require fresh announce inspection
# (inspect_known on reused profiles) because SQL templates omit bad URLs.
# A caller may identify managed hbids explicitly. Never guess from a path.
sub plan ( $class, $db, $scan, $result, $managed = {} ) {
  my $rows = $db->select(
    table  => 'torrent_occurrences',
    fields => [
      qw(hbid ih volume_uuid path inode size mtime ctime md5 announce_inspected_on)
    ] );
  my $relationships = $db->select(
        table  => 'torrent_trackers',
        fields =>
            [qw(relationship_id ih tracker_id keeper_hbid credential_id status)]
  );
  my %defaults = map { $_->{tracker_id} => $_->{default_credential_id} } @{
    $db->select( table  => 'trackers',
                 fields => [qw(tracker_id default_credential_id)] )};
  my %endpoints = map { $_->{endpoint_id} => $_ } @{
    $db->select( table  => 'tracker_endpoints',
                 fields => [qw(endpoint_id tracker_id status scheme port)] )};
  my ( %links, %locations, %candidates, %blocked, %counts, %plans );
  for my $link (
                 @{
                   $db->select(
                            table  => 'torrent_announces',
                            fields => [qw(hbid endpoint_id field tier position)]
                   )} )
  {
    $links{$link->{hbid}}{"$link->{tier}/$link->{position}"} =
        $link->{endpoint_id};
  }
  for my $path ( keys %{$scan->{files}} ) {
    my $file = $scan->{files}{$path};
    $locations{uc $file->{volume_uuid}}{$file->{path}} = $path;
  }

  # Only independent, fully inspected evidence can support a proposal.
  for my $row ( @$rows ) {
    my ( $id, $ih, $md5 ) = @$row{qw(hbid ih md5)};
    my $positions = $links{$id};
    unless ( $positions ) { next; }
    my %owners;
    for my $endpoint_id ( values %$positions ) {
      my $endpoint = $endpoints{$endpoint_id};
      if ( defined $endpoint->{tracker_id} ) {
        $owners{$endpoint->{tracker_id}} = 1;
      }
    }
    if ( keys %owners > 1 ) { ++$counts{combined}; next; }
    my ( $owner ) = keys %owners;
    unless ( defined $owner ) { next; }
    my $observation = $result->{inspection}{observations}{$md5 // ''};
    unless (    defined $row->{announce_inspected_on}
             && $observation
             && @{$observation->{entries}} == keys %$positions )
    {
      $blocked{$ih}{$owner} = 'inspection';
      next;
    }
    my $valid = 1;
    my %credentials;
    for my $entry ( @{$observation->{entries}} ) {
      my $endpoint_id = $positions->{"$entry->{tier}/$entry->{position}"};
      my $endpoint    = $endpoints{$endpoint_id // ''};
      unless (    $endpoint
               && defined $entry->{endpoint_id}
               && $entry->{endpoint_id} == $endpoint_id
               && defined $endpoint->{tracker_id}
               && $endpoint->{tracker_id} == $owner
               && $endpoint->{status} =~ /\A(?:ACTIVE|UNKNOWN)\z/
               && defined $endpoint->{port}
               && $endpoint->{scheme} ne 'wss'
               && $entry->{status} eq 'PENDING' )
      {
        $valid = 0;
        last;
      }
      if ( defined $entry->{candidate_id} ) {
        unless ( defined $entry->{credential_id} ) { $valid = 0; last; }
        $credentials{$entry->{credential_id}} = 1;
      }
    }
    unless ( $valid ) { ++$counts{excluded}; next; }
    my $uuid   = uc( $row->{volume_uuid}        // '' );
    my $path   = $locations{$uuid}{$row->{path} // ''};
    my $volume = $scan->{volume_plan}{registry}{$uuid};
    unless (    defined $path
             && $volume
             && $volume->{availability} eq 'MOUNTED'
             && !exists $result->{issues}{$path} )
    {
      $blocked{$ih}{$owner} = 'unavailable';
      next;
    }
    my $file = $scan->{files}{$path};
    my $mode = $file->{permission};
    unless (    $mode =~ /\A(?:readonly|include)\z/
             && $mode eq $volume->{permission} )
    {
      $blocked{$ih}{$owner} = 'permission';
      next;
    }

    # A file can move or change between discovery and selection. Reuse
    # the digest only while both the stored and live fingerprints agree.
    my @stat = Time::HiRes::lstat( $path );
    if (    !@stat
         || ( $stat[2] & 0170000 ) != 0100000
         || !-r $path
         || $stat[0] != $file->{device}
         || $stat[1] != $file->{inode}
         || $stat[7] != $file->{size}
         || sprintf( '%.0f', $stat[9] * 1000000 ) ne $file->{mtime}
         || sprintf( '%.0f', $stat[10] * 1000000 ) ne $file->{ctime}
         || grep { !defined $row->{$_} || $file->{$_} ne $row->{$_} }
         qw(inode size mtime ctime) )
    {
      $blocked{$ih}{$owner} = 'changed';
      next;
    }
    my $rank = 3;
    if    ( $managed->{$id} )                  { $rank = 1; }
    elsif ( $mode eq 'readonly' || !-w $path ) { $rank = 4; }
    elsif (    $volume->{internal}
            && !$volume->{removable}
            && !$volume->{ejectable} )
    {
      $rank = 2;
    }
    push @{$candidates{$ih}{$owner}},
        {
         hbid        => $id,
         md5         => $md5,
         rank        => $rank,
         credentials => [ keys %credentials ]};
  }

  # Only C2c needs durable evidence. Fetch it once, on first use.
  my $retained;
  my $domains = HBClient::Torrent::Domains->new( $db );
  my @reasons = qw(existing managed fixed external readonly);
  for my $relationship ( @$relationships ) {
    my ( $key, $ih, $owner, $keeper ) =
        @$relationship{qw(relationship_id ih tracker_id keeper_hbid)};
    my $plan = $plans{$key} =
        {ih => $ih, tracker_id => $owner, pass => 'deferred'};
    unless ( defined $owner
             && $relationship->{status} =~ /\A(?:PENDING|ACTIVE)\z/ )
    {
      $plan->{reason} = 'relationship';
      next;
    }
    if ( my $reason = $blocked{$ih}{$owner} ) {
      $plan->{reason} = $reason;
      next;
    }
    my $expected = $relationship->{credential_id} // $defaults{$owner};
    my ( @eligible, %digests );
    for my $copy ( @{$candidates{$ih}{$owner} // []} ) {
      if ( grep { !defined $expected || $_ != $expected }
           @{$copy->{credentials}} )
      {
        next;
      }
      if ( defined $keeper && $copy->{hbid} == $keeper ) { $copy->{rank} = 0; }
      $digests{$copy->{md5}} = 1;
      push @eligible, $copy;
    }
    $plan->{candidates} = scalar @eligible;
    if ( !@eligible
         || ( defined $keeper && !grep { $_->{hbid} == $keeper } @eligible ) )
    {
      $plan->{reason} = 'no_safe_choice';
      next;
    }
    my ( %all, %coverage );
    $plan->{pass} = @eligible == 1 ? 'A' : 'B';
    if ( keys %digests > 1 ) {

      # Compare each representation once. Rank physical copies only after
      # their representation has passed completeness.
      my %descriptive;
      my $complete = _complete_variants( $result->{decoded}, $ih, \%digests,
                                         \%descriptive );
      unless ( defined $complete ) {
        $plan->{pass}   = 'deferred';
        $plan->{reason} = 'missing_metadata';
        next;
      }

      # Only unresolved descriptive conflicts need C3a. Compare a temporary
      # projection and retain only originals already carrying the final URL.
      my $corrected = '';
      unless ( keys %descriptive || keys %$complete ) {
        my $projection =
            _comment_projection( $domains, $relationship, $result->{decoded},
                                 \%digests );
        if ( $projection->{ambiguous} ) {
          $db->{errors}->report(
                               condition  => 'ambiguous_domain_replacement',
                               severity   => 'NOTICE',
                               scope      => 'TORRENT',
                               ih         => $ih,
                               tracker_id => $owner,
                               field      => 'comment',
                               operation  => 'keeper selection',
                               message => 'Ambiguous comment domain replacement'
          );
        }
        if ( $projection->{records} ) {
          $complete = _complete_variants( $projection->{records},
                                          $ih, \%digests, \%descriptive );
          if ( keys %descriptive ) {
            for my $md5 ( keys %digests ) {
              unless (    $projection->{original}
                       && $projection->{original}{$md5} )
              {
                delete $complete->{$md5};
                delete $descriptive{$md5};
              }
            }
            unless ( keys %descriptive ) {
              $plan->{pass} = 'C';
              $plan->{reason} =
                  $projection->{original}
                  ? 'incomplete_corrected_copy'
                  : 'comment_reconstruction';
              next;
            }
            $corrected = 'C3a';
          }
        }

        # C3b must find one original carrying both correct comments and images.
        unless ( keys %descriptive || $projection->{ambiguous} ) {
          my $images = _image_projection( $domains, $relationship,
                      $projection->{records} // $result->{decoded}, \%digests );
          if ( $images->{ambiguous} ) {
            $db->{errors}->report(
                                 condition  => 'ambiguous_domain_replacement',
                                 severity   => 'NOTICE',
                                 scope      => 'TORRENT',
                                 ih         => $ih,
                                 tracker_id => $owner,
                                 field      => $images->{ambiguous},
                                 operation  => 'keeper selection',
                                 message => 'Ambiguous image domain replacement'
            );
          }
          if ( $images->{records} ) {
            $complete =
                _complete_variants( $images->{records}, $ih, \%digests,
                                    \%descriptive );
            if ( keys %descriptive ) {
              for my $md5 ( keys %descriptive ) {
                if (
                     $images->{changed}{$md5}
                     || ( $projection->{records}
                          && !$projection->{original}{$md5} ) )
                {
                  delete $complete->{$md5};
                  delete $descriptive{$md5};
                }
              }
              unless ( keys %descriptive ) {
                $plan->{pass}   = 'C';
                $plan->{reason} = 'image_reconstruction';
                next;
              }
              $corrected = 'C3b';
            }
          }
        }
      }
      if ( keys %$complete ) {
        $plan->{pass} = 'C1';
        if ( !$corrected && keys %$complete > 1 ) { ++$counts{C1_ties}; }
      } elsif ( keys %descriptive ) {

        # C2 compares verified endpoint IDs only within this ih and owner.
        # Never synthesize a list or choose a preferred domain or protocol.
        for my $md5 ( keys %digests ) {
          for my $entry (
                         @{$result->{inspection}{observations}{$md5}{entries}} )
          {
            my $id = $entry->{endpoint_id};
            $all{$id} = 1;
            $coverage{$md5}{$id} = 1;
          }
        }
        for my $md5 ( keys %descriptive ) {
          if ( keys %{$coverage{$md5}} == keys %all ) { $complete->{$md5} = 1; }
        }
        if ( keys %$complete ) {
          $plan->{pass} = keys %all == 1 ? 'C2a' : 'C2b';
        } else {

          # A provisional copy can omit endpoints only if this exact
          # relationship retains them independently of the source files.
          # This neither authorizes communication nor retires any copy.
          unless ( defined $retained ) {
            $retained = {};
            my $rows = $db->select( table  => 'torrent_tracker_endpoints',
                                    fields => [qw(relationship_id endpoint_id)]
            );
            for my $row ( @$rows ) {
              $retained->{$row->{relationship_id}}{$row->{endpoint_id}} = 1;
            }
          }
          if ( grep { !$retained->{$key}{$_} } keys %all ) {
            $plan->{pass}   = 'deferred';
            $plan->{reason} = 'missing_endpoint_association';
            next;
          }
          $plan->{pass}                 = 'C2c';
          $plan->{provisional}          = 1;
          $plan->{descriptive_variants} = scalar keys %descriptive;
          if ( !$corrected && keys %descriptive > 1 ) { ++$counts{C2c_ties}; }
        }
      }
      if ( $corrected ) {
        $plan->{coverage_pass} = $plan->{pass};
        ++$counts{$corrected . '_' . $plan->{pass}};
        $plan->{pass} = $corrected;
      }
      $plan->{complete_variants} = scalar keys %$complete;
      my $choices = $plan->{provisional} ? \%descriptive : $complete;
      unless ( keys %$choices ) {
        $plan->{pass} = 'C';
        next;
      }
      @eligible = grep { $choices->{$_->{md5}} } @eligible;
    }
    my ( $best ) =
        sort { $a->{rank} <=> $b->{rank} || $a->{hbid} <=> $b->{hbid} }
        @eligible;
    if ( $plan->{provisional} ) {
      my $present = $coverage{$best->{md5}};
      $plan->{omitted_endpoint_ids} =
          [ sort { $a <=> $b } grep { !$present->{$_} } keys %all ];
    }
    $plan->{proposed_hbid} = $best->{hbid};
    $plan->{reason}        = $reasons[ $best->{rank} ];
  }
  for my $plan ( values %plans ) { ++$counts{$plan->{pass}}; }
  return {plans => \%plans, counts => \%counts};
}

# C3a accepts only a host change. Scheme, torrent ID and every other
# byte must agree. Never mutate decoded data shared with another tracker.
sub _comment_projection ( $domains, $relationship, $decoded, $digests ) {
  my ( %comments, %original, %records );
  my $final;
  for my $md5 ( sort keys %$digests ) {
    my $record = $decoded->{$md5};
    $records{$md5} = $record;
    my $url = $record->{outer}{comment};
    unless ( defined $url && length $url ) { next; }
    if     ( ref $url )                    { return {}; }
    my $resolution = $comments{$url} //=
        $domains->resolve_url(
                             $url,
                             context         => 'COMMENT',
                             tracker_id      => $relationship->{tracker_id},
                             relationship_id => $relationship->{relationship_id}
        );
    if ( $resolution->{disposition} eq 'AMBIGUOUS' ) {
      return {ambiguous => 1};
    }
    unless ( defined $resolution->{url} ) { return {}; }
    $final //= $resolution->{url};
    unless ( $resolution->{url} eq $final ) { return {}; }
    if     ( $url eq $final )               { $original{$md5} = 1; }
    else {
      $records{$md5} =
          {%$record, outer => {%{$record->{outer}}, comment => $final}};
    }
  }
  unless ( keys %comments > 1 ) { return {}; }
  return {
          records  => \%records,
          original => keys( %original ) ? \%original : undef};
}

# Each representation is a subset of the union of distinct path/value
# pairs. Equal cardinality therefore proves coverage. Never log these keys:
# the outer dictionary can contain authenticated URLs.
sub _complete_variants ( $decoded, $ih, $digests, $descriptive = {} ) {
  local $Storable::canonical = 1;
  my ( %union, %sizes, %announce_items, %metadata_sizes );
  for my $md5 ( keys %$digests ) {
    my $record = $decoded->{$md5};
    unless ( $record && $record->{ih} eq $ih && ref $record->{outer} eq 'HASH' )
    {
      return undef;
    }
    my %items;
    my @pending = ( [ $record->{outer}, [] ] );
    while ( @pending ) {
      my ( $dict, $path ) = @{pop @pending};
      for my $key ( keys %$dict ) {
        if (
             !@$path
             && (    $key eq 'creation date'
                  || $key eq 'created by'
                  || $key eq 'modification date'
                  || $key eq 'encoding' ) )
        {
          next;
        }
        my $value = $dict->{$key};
        if ( !ref $value && !length $value ) { next; }
        my $location = [ @$path, $key ];
        if ( ref $value eq 'HASH' ) {
          push @pending, [ $value, $location ];
          next;
        }

        # Compare tag membership by library label. Preserve type and order
        # for all other lists.
        if (    @$path == 1
             && $path->[0] eq 'metadata'
             && $key eq 'taglist'
             && ref $value eq 'ARRAY' )
        {
          for my $tag ( @$value ) {
            my $label = HBClient::Tags->label( $tag );
            $items{nfreeze( [ $location, 'tag', $label ] )} = 1;
          }
        } else {
          my $item = nfreeze( [ $location, 'value', $value ] );
          $items{$item} = 1;
          if ( !@$path && ( $key eq 'announce' || $key eq 'announce-list' ) ) {
            $announce_items{$item} = 1;
          }
        }
      }
    }
    $sizes{$md5} = scalar keys %items;
    $metadata_sizes{$md5} =
        scalar grep { !exists $announce_items{$_} } keys %items;
    for my $item ( keys %items ) { $union{$item} = 1; }
  }
  my $required = scalar keys %union;

  # Reuse the C1 comparison. Only the two outer announce fields are
  # assessed by endpoint coverage instead of exact value in C2.
  my $metadata_required = $required - scalar keys %announce_items;
  for my $md5 ( keys %metadata_sizes ) {
    if ( $metadata_sizes{$md5} == $metadata_required ) {
      $descriptive->{$md5} = 1;
    }
  }
  return {map { $_ => 1 } grep { $sizes{$_} == $required } keys %sizes};
}

# Work on copies. Consume each URL as a unit so a URL embedded in its
# query cannot be mistaken for an independent image. Keep markup verbatim.
sub _image_projection ( $domains, $relationship, $decoded, $digests ) {
  my ( %records, %changed, %cache );
  for my $md5 ( keys %$digests ) {
    my $record = $decoded->{$md5};
    my %outer  = %{$record->{outer}};
    $records{$md5} = {%$record, outer => \%outer};
    my @fields = ( \%outer );
    if ( ref $outer{metadata} eq 'HASH' ) {
      $outer{metadata} = {%{$outer{metadata}}};
      push @fields, $outer{metadata};
    }
    for my $fields ( @fields ) {
      for my $field ( 'cover url', 'description' ) {
        my $text = $fields->{$field};
        unless ( defined $text && !ref $text ) { next; }
        my $offset = 0;
        my $copy   = '';
        while ( $text =~
m{(?:\A|[\s=>\]"'])(https?://)([a-z0-9.-]+)(?::[0-9]{1,5})?/[^\s\[\]"'<>]*}iag
            )
        {
          my ( $host, $start, $end ) = ( $2, $-[2], $+[2] );
          my $resolution = $cache{$field}{$host} //=
              $domains->resolve(
               $host,
               context => $field eq 'description' ? 'DESCRIPTION' : 'COVER_URL',
               tracker_id      => $relationship->{tracker_id},
               relationship_id => $relationship->{relationship_id} );
          if ( $resolution->{disposition} eq 'AMBIGUOUS' ) {
            return {ambiguous => $field};
          }
          unless ( $resolution->{disposition} eq 'RESOLVED' ) { next; }
          $copy .= substr( $text, $offset, $start - $offset )
              . $resolution->{replacement};
          $offset = $end;
        }
        if ( $offset ) {
          $fields->{$field} = $copy . substr( $text, $offset );
          $changed{$md5} = 1;
        }
      }
    }
  }
  unless ( keys %changed ) { return {}; }
  return {records => \%records, changed => \%changed};
}

1;
