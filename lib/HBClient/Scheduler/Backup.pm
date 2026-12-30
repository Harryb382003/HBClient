package HBClient::Scheduler::Backup;
use v5.40;
use common::sense;

use feature    qw(signatures isa);
use List::Util qw(max);

sub new ( $class, %options ) {
  my $db = $options{db};
  unless ( $db isa HBClient::DB::Core ) {
    die "Backup scheduling requires an HBClient::DB::Core object\n";
  }
  my $config = $options{config};
  if ( defined $config && !( $config isa HBClient::Config ) ) {
    die "Expected an HBClient::Config object\n";
  }
  my $clock = $options{clock} // sub { return time; };
  unless ( ref $clock eq 'CODE' ) { die "Expected a clock callback\n"; }
  return bless {db => $db, config => $config, clock => $clock}, $class;
}

sub due ( $self ) {
  return $self->status->{due};
}

# One application tick can publish at most one snapshot, even when both
# triggers are due. The writer owns the baseline and the shared retry gate.
sub run ( $self, %options ) {
  my $ready = delete $options{ready} // 0;
  if ( keys %options || ref $ready || $ready !~ /\A[01]\z/ ) {
    die "Expected ready => 0 or 1\n";
  }
  my $status = $self->_decision( $ready );
  unless ( $status->{due} ) { return {%$status, attempted => 0}; }

  my $path    = eval { $self->{db}->backup( clock => $self->{clock} ) };
  my $failure = $@;
  if ( defined $path ) {
    return {
            disposition => 'COMPLETED',
            attempted   => 1,
            reasons     => $status->{reasons},
            path        => $path};
  }

  # DB::backup already logged the cause. Do not retry into a suspended
  # writer or carry a delay over a newly recorded successful baseline.
  my $current = $self->status;
  if ( $current->{blocked_by}
       || ( $current->{last_backup_id} // '' ) ne
       ( $status->{last_backup_id} // '' ) )
  {
    return {
            disposition => 'FAILED',
            attempted   => 1,
            reasons     => $status->{reasons},
            message     => "$failure",
            blocked_by  => $current->{blocked_by}};
  }
  my $deadline = $current->{checked_epoch} + $status->{backup_retry_interval};
  my $events   = join ',',
      grep { $_ eq 'startup' || $_ eq 'import' || $_ eq 'recovery' }
      @{$status->{reasons}};
  my $saved = eval { $self->{db}->record_backup_retry( $deadline, $events ) };
  my $result = {
                disposition       => 'FAILED',
                attempted         => 1,
                reasons           => $status->{reasons},
                message           => "$failure",
                retry_after_epoch => $deadline,
                retry_persisted   => $saved ? 1 : 0};
  unless ( $saved ) { $result->{retry_error} = "$@"; }
  return $result;
}

# A decision never consumes a trigger. Only a published backup with a
# committed baseline resets the elapsed time and activity measurements.
sub status ( $self ) {
  return $self->_decision( 0 );
}

sub _decision ( $self, $ready ) {
  my $state = $self->{db}->backup_schedule_input( $ready );
  if ( my $blocker = $state->{blocked_by} ) {
    my $disposition =
        (    $blocker eq 'active_transaction'
          || $blocker eq 'backup_running'
          || $blocker eq 'recovery_in_progress' )
        ? 'DEFERRED'
        : 'SUSPENDED';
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

  my $events = delete $state->{events};
  if ( $events->{startup} && $config->get( 'backup_on_startup' ) ) {
    push @reasons, 'startup';
  }
  if ( $events->{import} && $config->get( 'backup_after_import' ) ) {
    push @reasons, 'import';
  }
  if ( $events->{recovery} && $config->get( 'backup_after_recovery' ) ) {
    push @reasons, 'recovery';
  }

  my $retry_wait = 0;
  if ( defined $state->{retry_after_epoch} ) {
    $retry_wait = max( 0, $state->{retry_after_epoch} - $now );
  }
  my $disposition = 'WAITING';
  if    ( @reasons ) { $disposition = $retry_wait ? 'RETRY_WAIT' : 'DUE'; }
  elsif ( !$interval && !$threshold ) { $disposition = 'DISABLED'; }
  return {
          %$state,
          disposition             => $disposition,
          due                     => $disposition eq 'DUE' ? 1 : 0,
          retry_seconds_remaining => $retry_wait,
          backup_retry_interval   => $config->get( 'backup_retry_interval' ),
          reasons                 => \@reasons,
          checked_epoch           => $now,
          baseline_epoch          => $baseline,
          elapsed_seconds         => $elapsed,
          backup_interval         => $interval,
          backup_operations       => $threshold,
          deadline_epoch          => $deadline,
          seconds_remaining       => $seconds_remaining,
          overdue_seconds         => $overdue_seconds,
          operations_remaining    => $operations_remaining};
}
1;
