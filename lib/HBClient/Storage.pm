package HBClient::Storage;
use v5.40;
use common::sense;
use feature qw(signatures);
use File::Spec;
use HBClient::Config;
use List::Util qw(max);
use POSIX      qw(ceil);
use Errno      qw(EACCES EPERM);

sub new ( $class, %options ) {
  my $config = delete $options{config};
  unless ( defined $config ) {
    my %settings = %options;
    delete @settings{qw(errors space_probe)};
    $config = HBClient::Config->new( %settings );
  }
  unless (
    ref $config eq 'HBClient::Config'
    && ( !defined $options{space_probe} || ref $options{space_probe} eq 'CODE' )
      )
  {
    my $message = "Invalid storage settings\n";
    if ( $options{errors} ) {
      die $options{errors}->failure( 'options_invalid', $message );
    }
    die $message;
  }
  return
      bless {
             reserve_percent => $config->get( 'reserve_percent' ),
             space_probe     => $options{space_probe}
      }, $class;
}

# Only measure the exact destination. A missing directory does not establish
# that the volume is offline. Only a caller with volume knowledge can say so.
sub status ( $self, %options ) {
  my $path = $options{path};
  unless (    defined $path
           && !ref $path
           && length $path
           && index( $path, "\0" ) < 0 )
  {
    die "Expected a destination directory\n";
  }
  $path = File::Spec->rel2abs( $path );
  my $status = {path => $path, disposition => 'UNKNOWN'};
  if ( defined $options{volume_online} && !$options{volume_online} ) {
    $status->{disposition} = 'VOLUME_OFFLINE';
    return $status;
  }
  my @before = stat $path;
  unless ( @before ) {
    if ( $!{EACCES} || $!{EPERM} ) { $status->{disposition} = 'ACCESS_DENIED'; }
    return $status;
  }
  unless ( -d _ ) { return $status; }
  unless ( -w $path && -x $path ) {
    $status->{disposition} = 'ACCESS_DENIED';
    return $status;
  }
  my ( $capacity, $available );
  if ( $self->{space_probe} ) {
    my $completed = eval {
      ( $capacity, $available ) = $self->{space_probe}->( $path );
      1;
    };
    unless ( $completed ) { return $status; }
  } else {
    local $ENV{LC_ALL} = 'C';
    my $pipe;
    unless ( open( $pipe, '-|', '/bin/df', '-Pk', $path ) ) { return $status; }
    my @lines = <$pipe>;
    if (    close( $pipe )
         && @lines == 2
         && $lines[1] =~ /^.*?\s+([0-9]+)\s+[0-9]+\s+([0-9]+)\s+[0-9]+%\s+/ )
    {
      ( $capacity, $available ) = ( $1 * 1024, $2 * 1024 );
    }
  }

  # Discard stale capacity if the destination changed during the probe.
  my @after = stat $path;
  unless (    @after
           && $before[0] == $after[0]
           && $before[1] == $after[1]
           && defined $capacity
           && !ref $capacity
           && $capacity =~ /\A[1-9][0-9]*\z/
           && defined $available
           && !ref $available
           && $available =~ /\A[0-9]+\z/
           && $available <= $capacity )
  {
    return $status;
  }
  my $reserve = ceil( $capacity * $self->{reserve_percent} / 100 );
  return {
          %$status,
          disposition     => 'NORMAL',
          capacity_bytes  => $capacity,
          available_bytes => $available,
          reserve_bytes   => $reserve,
          usable_bytes    => max( 0, $available - $reserve )};
}

# Forecast is total anticipated demand, including the immediate operation.
# Raw free space must cover the reserve even if required is zero.
sub assess ( $self, %options ) {
  my $required    = $options{required};
  my $anticipated = $options{anticipated} // $required;
  for my $bytes ( $required, $anticipated ) {
    unless ( defined $bytes && !ref $bytes && $bytes =~ /\A[0-9]+\z/ ) {
      die "Expected a nonnegative byte count\n";
    }
  }
  if ( $anticipated < $required ) {
    die "Forecast below immediate requirement\n";
  }
  my $status = $self->status( %options );
  $status->{required_bytes}    = $required;
  $status->{anticipated_bytes} = $anticipated;
  $status->{allowed}           = 0;
  unless ( $status->{disposition} eq 'NORMAL' ) { return $status; }
  my $available = $status->{available_bytes};
  my $execution = $status->{reserve_bytes} + $required;
  my $warning   = $status->{reserve_bytes} + $anticipated;
  $status->{execution_bytes}          = $execution;
  $status->{warning_bytes}            = $warning;
  $status->{shortfall_bytes}          = max( 0, $execution - $available );
  $status->{forecast_shortfall_bytes} = max( 0, $warning - $available );

  if ( $available < $execution ) {
    $status->{disposition} = 'INSUFFICIENT_SPACE';
  } else {
    $status->{allowed} = 1;
    if ( $available < $warning ) { $status->{disposition} = 'WARNING'; }
  }
  return $status;
}
1;
