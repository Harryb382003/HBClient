package HBClient::Backup;
use v5.40;
use common::sense;
use feature    qw(signatures isa);
use List::Util qw(max);

sub new ( $class, %options ) {
  my $db = $options{db};
  unless ( $db isa HBClient::DB ) {
    die "Backup scheduling requires an HBClient::DB object\n";
  }
  my $config = $options{config};
  if ( defined $config && !( $config isa HBClient::Config ) ) {
    die "Expected an HBClient::Config object\n";
  }
  my $clock = $options{clock} // sub { return time; };
  unless ( ref $clock eq 'CODE' ) { die "Expected a clock callback\n"; }
  return bless {db => $db, config => $config, clock => $clock}, $class;
}

# A decision never consumes a trigger. Only a published backup with a
# committed baseline resets the elapsed time and activity measurements.
sub status ( $self ) {
  my $state = $self->{db}->backup_schedule_input;
  if ( my $blocker = $state->{blocked_by} ) {
    my $disposition =
        $blocker eq 'active_transaction' ? 'DEFERRED' : 'SUSPENDED';
    return {
            disposition => $disposition,
            blocked_by  => $blocker,
            due         => 0,
            reasons     => []};
  }
  my $profile_config = delete $state->{config};
  my $config         = $self->{config} // $profile_config;
  my $interval       = $config->get( 'backup_interval' );
  my $threshold      = $config->get( 'backup_operations' );
  my $now            = $self->{clock}->();
  unless ( defined $now && !ref $now && $now =~ /\A[0-9]+\z/ ) {
    die "Backup clock must return whole nonnegative epoch seconds\n";
  }
  my $baseline = $state->{last_backup_epoch} // $state->{created_on};
  my $elapsed  = max( 0, $now - $baseline );
  my @reasons;
  my ( $deadline, $seconds_remaining, $overdue_seconds, $operations_remaining );

  # The interval is a maximum age even when the client is idle.
  if ( $interval ) {
    $deadline          = $baseline + $interval;
    $seconds_remaining = max( 0, $deadline - $now );
    $overdue_seconds   = max( 0, $now - $deadline );
    if ( $elapsed >= $interval ) { push @reasons, 'interval'; }
  }
  if ( $threshold ) {
    $operations_remaining =
        max( 0, $threshold - $state->{operations_since_backup} );
    unless ( $operations_remaining ) { push @reasons, 'operations'; }
  }

  my $disposition = 'WAITING';
  if    ( @reasons )                  { $disposition = 'DUE'; }
  elsif ( !$interval && !$threshold ) { $disposition = 'DISABLED'; }
  return {
          %$state,
          disposition          => $disposition,
          due                  => @reasons ? 1 : 0,
          reasons              => \@reasons,
          checked_epoch        => $now,
          baseline_epoch       => $baseline,
          elapsed_seconds      => $elapsed,
          backup_interval      => $interval,
          backup_operations    => $threshold,
          deadline_epoch       => $deadline,
          seconds_remaining    => $seconds_remaining,
          overdue_seconds      => $overdue_seconds,
          operations_remaining => $operations_remaining};
}

sub due ( $self ) {
  return $self->status->{due};
}
1;
