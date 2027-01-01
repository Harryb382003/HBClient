package HBClient::Injector::Volume;
use v5.40;
use common::sense;

use feature qw(signatures);

sub discover ( $class, $db, $source, $roots ) {
  my $known = $db->select(table  => 'volumes',
                          fields => [qw(volume_uuid name mount_point last_seen)]
  );
  my $result = $source->discover( $roots, $known );
  $class->reconcile( $db, $result->{volume_plan} );
  return $result;
}

# Record even excluded media, but never erase a last known mount or infer
# removal from a failed probe. Runtime permissions stay outside SQLite.
sub reconcile ( $class, $db, $plan ) {
  return $db->transaction(
    sub {
      my $known = $db->select(
                          table  => 'volumes',
                          fields => [qw(volume_uuid name mount_point last_seen)]
      );
      my %existing = map { uc( $_->{volume_uuid} ) => $_ } @$known;
      for my $row ( @{$plan->{observations}} ) {
        my %values = %$row;
        my $uuid   = delete $values{volume_uuid};
        if ( my $old = $existing{$uuid} ) {
          if ( $values{last_seen} < $old->{last_seen} ) { next; }
          $db->update(
                       table => 'volumes',
                       where => {volume_uuid => $old->{volume_uuid}},
                       set   => \%values );
        } else {
          $db->insert(table   => 'volumes',
                      records => [ {%$row, discovered_on => $row->{last_seen}} ]
          );
        }
      }
      return {ok => 1};
    } );
}
1;
