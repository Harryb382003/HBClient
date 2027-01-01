package HBClient::Source::Core;
use v5.40;
use common::sense;

use feature qw(signatures);
use File::Spec;

use HBClient::Config;
use HBClient::Source::Local;
use HBClient::Source::Volume;

sub new ( $class, %options ) {
  my $snapshot = delete $options{volume_snapshot};
  my $probe    = delete $options{volume_probe};
  my $errors   = delete $options{errors};
  my $config   = delete $options{config};
  if ( $config && keys %options ) {
    die "Choose a config object or configuration options\n";
  }
  $config //= HBClient::Config->new( %options );
  return
      bless {
             config       => $config,
             snapshot     => $snapshot,
             volume_probe => $probe,
             errors       => $errors
      },
      $class;
}

sub discover ( $self, $roots, $known = [] ) {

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
  my $volume =
      HBClient::Source::Volume->new( snapshot => $self->{snapshot},
                                     probe    => $self->{volume_probe} );
  my $plan = $volume->plan( $self->{config}, $known );
  if ( $self->{errors} ) {
    for my $issue ( @{$plan->{issues}} ) {
      $self->{errors}
          ->report( %$issue, scope => 'VOLUME', operation => 'inventory' );
    }
  }
  my $result = $local->discover( $roots, $volume );
  $result->{volume_plan} = $plan;
  for my $issue ( @{$plan->{issues}} ) {
    push @{$result->{failures}}, {%$issue, operation => 'inventory'};
  }
  $result->{exclusions} = \%exclusions;
  return $result;
}
1;
