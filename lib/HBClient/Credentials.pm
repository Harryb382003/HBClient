package HBClient::Credentials;
use v5.40;
use common::sense;

use feature qw(signatures);

# Resolve a reference only. Transport must separately check the destination,
# quarantine policy and permission to announce before accessing the secret.
sub effective_reference ( $class, $db, $relationship_id ) {
  my ( $relationship ) = @{
    $db->select(
                 table  => 'torrent_trackers',
                 fields => [qw(tracker_id credential_id)],
                 where  => {relationship_id => $relationship_id} )};
  unless ( $relationship && defined $relationship->{tracker_id} ) {
    return undef;
  }
  my $tracker_id    = $relationship->{tracker_id};
  my $credential_id = $relationship->{credential_id};
  unless ( defined $credential_id ) {
    my ( $tracker ) = @{
      $db->select(
                   table  => 'trackers',
                   fields => ['default_credential_id'],
                   where  => {tracker_id => $tracker_id} )};
    $credential_id = $tracker->{default_credential_id};
  }
  unless ( defined $credential_id ) { return undef; }
  my ( $credential ) = @{
    $db->select(
           table  => 'tracker_credentials',
           fields => ['secret_ref'],
           where => {tracker_id => $tracker_id, credential_id => $credential_id}
    )};
  return $credential->{secret_ref};
}
1;
