package HBClient::Credentials;
use v5.40;
use common::sense;

use feature qw(signatures);

# One in-memory comparison per distinct candidate and owner. Numeric handles
# can travel with observations without putting passkeys in diagnostic data.
sub new ( $class, $db ) {
  my $self = bless {values => [], index => {}, known => {}}, $class;
  for my $row ( @{$db->_acquisition_credentials} ) {
    my ( $owner, $value, $id ) =
        @$row{qw(tracker_id credential_value credential_id)};
    if ( defined $value ) {
      $self->{known}{$owner}{$value} = $id;
      $self->{available}{$id} = 1;
    }
  }
  return $self;
}

sub available ( $self, $id ) { return $self->{available}{$id} // 0; }

sub candidate ( $self, $number ) {
  unless ( defined $number && $number =~ /\A[1-9][0-9]*\z/ ) { return undef; }
  return $self->{values}[ $number - 1 ];
}

sub capture ( $self, $owner, $value ) {
  my $id = $self->{index}{$owner}{$value};
  unless ( defined $id ) {
    $id = push @{$self->{values}}, $value;
    $self->{index}{$owner}{$value} = $id;
  }
  return ( $id, $self->{known}{$owner}{$value} );
}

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
