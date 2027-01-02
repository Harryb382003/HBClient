package HBClient::Imghosts;
use v5.40;
use common::sense;

use feature qw(signatures);

use HBClient::Torrent::Domains;

sub new ( $class, $db ) { return bless {db => $db}, $class; }

# Historical and rejected associations remain visible to management tools.
# A selected preference is never permission to contact a blocked hostname.
sub choices ( $self, $tracker_id ) {
  my $db = $self->{db};
  my $links = $db->select(
                           table  => 'tracker_imghosts',
                           fields => [qw(imghost_id role)],
                           where  => {tracker_id => $tracker_id} );
  my $rows = $db->select(
                    table  => 'domains',
                    fields => [qw(domain_id hostname status)],
                    where => {domain_id => [ map { $_->{imghost_id} } @$links ]}
  );
  my %hosts  = map { $_->{domain_id} => $_ } @$rows;
  my $safety = HBClient::Torrent::Domains->new( $db, blocks_only => 1 );
  for my $link ( @$links ) {
    my $host = $hosts{$link->{imghost_id}};
    $link->{imghost} = $host->{hostname};
    $link->{status}  = $host->{status};
    $link->{blocked} = $safety->blocked( $host->{hostname} );
  }
  return [ sort { $a->{imghost} cmp $b->{imghost} } @$links ];
}

# Explicit user action. Add a hostname or select a current alternative.
# Never silently restore rejected associations or move replacement rules.
sub prefer ( $self, $tracker_id, $imghost ) {
  unless (    defined $imghost
           && !ref $imghost
           && $imghost =~ /\A[a-zA-Z0-9.-]+\z/ )
  {
    die "Expected a hostname only\n";
  }
  $imghost = lc $imghost;
  $imghost =~ s/\.\z//;
  unless ( $imghost =~ /\A[^.]+\..*[^.]\z/ ) {
    die "Expected a fully qualified hostname\n";
  }
  my $db = $self->{db};
  return $db->transaction(
    sub {
      my $now          = time;
      my $choices      = $self->choices( $tracker_id );
      my ( $old )      = grep { $_->{role} eq 'PREFERRED' } @$choices;
      my ( $selected ) = grep { lc( $_->{imghost} ) eq $imghost } @$choices;
      my $safety = HBClient::Torrent::Domains->new( $db, blocks_only => 1 );
      if ( $safety->blocked( $imghost ) ) { die "Blocked imghost\n"; }
      if ( $selected && $selected->{role} eq 'PREFERRED' ) {
        return {ok => 1, imghost_id => $selected->{imghost_id}};
      }
      if ( $selected && $selected->{role} !~ /\A(?:ALTERNATIVE|PENDING)\z/ ) {
        die "Review historical or rejected association first\n";
      }
      my $domain = $db->select(
                                table  => 'domains',
                                fields => ['domain_id'],
                                where  => {hostname => $imghost}
      )->[0];
      my $id = $domain
          ? $domain->{domain_id}
          : $db->insert(
                    table   => 'domains',
                    records => [ {hostname => $imghost, discovered_on => $now} ]
      )->[0]{domain_id};
      if ( $old ) {
        $db->update(
              table => 'tracker_imghosts',
              where =>
                  {tracker_id => $tracker_id, imghost_id => $old->{imghost_id}},
              set => {role => 'ALTERNATIVE', modified_on => $now} );
      }
      my $key = {tracker_id => $tracker_id, imghost_id => $id};
      if ( $selected ) {
        $db->update(
                     table => 'tracker_imghosts',
                     where => $key,
                     set   => {
                             role         => 'PREFERRED',
                             confirmed_on => $now,
                             modified_on  => $now
                     } );
      } else {
        $db->insert(
                     table   => 'tracker_imghosts',
                     records => [
                                  {
                                   %$key,
                                   role          => 'PREFERRED',
                                   discovered_on => $now,
                                   confirmed_on  => $now}
                     ] );
      }
      return {ok => 1, imghost_id => $id};
    },
    operations => 1 );
}
1;
