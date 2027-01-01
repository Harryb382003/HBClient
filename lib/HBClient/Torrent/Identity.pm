package HBClient::Torrent::Identity;
use v5.40;
use common::sense;

use feature qw(signatures);

# Explicit validator for callers whose dataset identifier is an ih.
sub validate ( $ih, $record ) {
  unless ( $ih =~ /\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/ ) { return 'Invalid ih'; }
  if     ( ref $record eq 'HASH' && defined $record->{ih_v2} ) {
    my $alias = $record->{ih_v2};
    unless (    length( $ih ) == 40
             && !ref $alias
             && $alias =~ /\A[0-9a-f]{64}\z/ )
    {
      return 'Invalid hybrid ih_v2';
    }
  }
  return undef;
}
1;
