package HBClient::Injector::Tags;
use v5.40;
use common::sense;

use Encode  qw(decode FB_CROAK LEAVE_SRC);
use feature qw(signatures);

use HBClient::Tags;

# Library entries may stand alone. Assignments commit with the ih and its
# inspection marker. No decision here grants permission to edit a file.
sub prepare ( $class, $db, $errors, $result ) {
  my ( %wanted, %names );
  my $changes = $result->{changes};
  for my $record ( values %{$result->{decoded}} ) {
    my $ih = $record->{ih};
    unless ( exists $changes->{$ih} ) { next; }
    my $metadata = $record->{outer}{metadata};
    unless ( ref $metadata eq 'HASH' && exists $metadata->{taglist} ) { next; }
    my $list    = $metadata->{taglist};
    my $invalid = ref $list ne 'ARRAY';
    unless ( $invalid ) {
      for my $entry ( @$list ) {
        my $name = HBClient::Tags->label( $entry );
        my $text = eval {
          defined $name && !ref $name
              ? decode( 'UTF-8', $name, FB_CROAK | LEAVE_SRC )
              : undef;
        };
        unless ( defined $text && $text =~ /\S/u && index( $text, "\0" ) < 0 ) {
          $invalid = 1;
          next;
        }
        $wanted{$ih}{$name} = 1;
        $names{$name} = 1;
      }
    }
    if ( $invalid ) {
      $errors->report(
                       condition => 'invalid_embedded_tag',
                       scope     => 'TORRENT',
                       severity  => 'NOTICE',
                       ih        => $ih,
                       field     => 'metadata.taglist',
                       operation => 'tag acquisition',
                       message   => 'Skipped invalid embedded tag data' );
    }
  }
  unless ( keys %names ) { return; }
  my @fields  = qw(tag_id tag status replacement_tag_id);
  my $library = $db->select( table => 'tags', fields => \@fields );
  my %by_name = map { $_->{tag}    => $_ } @$library;
  my %by_id   = map { $_->{tag_id} => $_ } @$library;
  my $now     = time;
  my %new;

  for my $name ( sort keys %names ) {
    unless ( exists $by_name{$name} ) {
      my $number = 1 + keys %new;
      $new{$number} = {
                       tag           => $name,
                       source        => 'IMPORTED',
                       status        => 'ACTIVE',
                       exportable    => 1,
                       discovered_on => $now};
    }
  }
  if ( keys %new ) {
    my $report = $db->verified_batches(
      \%new,
      validate => sub ( $key, $row ) { return undef; },
      write    => sub ( $key, $row ) {
        return $db->insert( table => 'tags', records => [$row] )->[0];
      },
      read => sub ( $ids ) {
        my @numbers = map { $_->{tag_id} } values %$ids;
        my $rows = $db->select(
              table  => 'tags',
              fields => [qw(tag_id tag source status exportable discovered_on)],
              where  => {tag_id => \@numbers} );
        my %saved = map { $_->{tag_id} => $_ } @$rows;
        return {map { $_ => $saved{$ids->{$_}{tag_id}} } keys %$ids};
      } );
    unless ( $report->{ok} && @{$report->{committed}} == keys %new ) {
      die "Incomplete tag inventory\n";
    }
    for my $key ( keys %new ) {
      my $row = $new{$key};
      $by_name{$row->{tag}} = {%$row, %{$report->{identities}{$key}}};
    }
  }

  # Existing rows include individual suppressions. Missing evidence never
  # revokes a prior assignment. Multiple spellings may resolve to one ID.
  my $existing = $db->select(
                              table  => 'torrent_tags',
                              fields => [qw(ih tag_id)],
                              where  => {ih => [ keys %wanted ]} );
  my %assigned;
  for my $row ( @$existing ) { $assigned{$row->{ih}}{$row->{tag_id}} = 1; }
  for my $ih  ( keys %wanted ) {
    for my $name ( sort keys %{$wanted{$ih}} ) {
      my $tag = $by_name{$name};
      if ( $tag->{status} eq 'REDIRECTED' ) {
        $tag = $by_id{$tag->{replacement_tag_id}};
      }
      unless ( $tag->{status} eq 'ACTIVE' ) { next; }
      my $id = $tag->{tag_id};
      if ( $assigned{$ih}{$id}++ ) { next; }
      push @{$changes->{$ih}{tags}},
          {
           ih          => $ih,
           tag_id      => $id,
           source      => 'IMPORTED',
           status      => 'ACTIVE',
           assigned_on => $now};
    }
  }
}
1;
