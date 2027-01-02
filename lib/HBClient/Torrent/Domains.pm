package HBClient::Torrent::Domains;
use v5.40;
use common::sense;

use feature qw(signatures);

# Snapshot once per inspection. A blocked parent applies at DNS label
# boundaries even when a child has a separate active record.
sub new ( $class, $db ) {
  my $rows = $db->select( table => 'domains', fields => [qw(hostname status)] );
  my %blocked = map { lc( $_->{hostname} ) => 1 }
      grep { $_->{status} eq 'LOST' || $_->{status} eq 'QUARANTINED' } @$rows;
  return bless {blocked => \%blocked}, $class;
}

sub blocked ( $self, $hostname ) {
  my $host = lc $hostname;
  $host =~ s/\.$//;
  while ( length $host ) {
    if     ( $self->{blocked}{$host} ) { return 1; }
    unless ( $host =~ s/^[^.]+\.// )   { last; }
  }
  return 0;
}
1;
