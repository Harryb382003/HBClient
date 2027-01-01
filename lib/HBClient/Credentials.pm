package HBClient::Credentials;
use v5.40;
use common::sense;

use feature qw(signatures);

# Selection does not authorize an announce. A missing value on an override
# must never silently select another account's default.
sub effective_value ( $class, $db, $relationship_id ) {
  return $db->_effective_credential( $relationship_id );
}

# Replacing a value keeps all explicit and inherited assignments intact.
sub replace ( $class, $db, $tracker_id, $credential_id, $value ) {
  return
      $db->_write_credential( $tracker_id, $value,
                              {credential_id => $credential_id} );
}

sub store ( $class, $db, $tracker_id, $type, $value, $discovered_on = time ) {
  return
      $db->_write_credential(
                              $tracker_id,
                              $value,
                              {
                               credential_type => $type,
                               discovered_on   => $discovered_on
                              } );
}
1;
