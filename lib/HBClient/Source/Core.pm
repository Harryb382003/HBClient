package HBClient::Source::Core;
use v5.40;
use common::sense;

use feature qw(signatures);
use File::Spec;

use HBClient::Config;
use HBClient::Source::Local;

sub new ( $class, %options ) {
  my $errors = delete $options{errors};
  my $config = delete $options{config};
  if ( $config && keys %options ) {
    die "Choose a config object or configuration options\n";
  }
  $config //= HBClient::Config->new( %options );
  return bless {config => $config, errors => $errors}, $class;
}

sub discover ( $self, $roots ) {

  # Keep reasons here so a future migration can relax one client's exclusions
  # without overriding another client's protection or a user quarantine.
  my %exclusions;
  for my $directory ( @{$self->{config}->get( 'excluded_directories' )} ) {
    my $path = File::Spec->canonpath( $directory );
    $exclusions{$path}{excluded_directories} = 1;
  }
  my $local =
      HBClient::Source::Local->new(
                              excluded_directories => [ sort keys %exclusions ],
                              errors               => $self->{errors} );
  my $result = $local->discover( $roots );
  $result->{exclusions} = \%exclusions;
  return $result;
}
1;
