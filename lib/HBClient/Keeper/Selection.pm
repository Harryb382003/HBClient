package HBClient::Keeper::Selection;
use v5.40;
use common::sense;

use feature     qw(signatures);
use Time::HiRes ();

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
    if ( keys %digests > 1 ) { $plan->{pass} = 'C'; next; }
    my ( $best ) =
        sort { $a->{rank} <=> $b->{rank} || $a->{hbid} <=> $b->{hbid} }
        @eligible;
    $plan->{pass}          = @eligible == 1 ? 'A' : 'B';
    $plan->{proposed_hbid} = $best->{hbid};
    $plan->{reason}        = $reasons[ $best->{rank} ];
  }
  for my $plan ( values %plans ) { ++$counts{$plan->{pass}}; }
  return {plans => \%plans, counts => \%counts};
}
1;
