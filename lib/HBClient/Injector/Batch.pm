package HBClient::Injector::Batch;
use v5.40;
use common::sense;

use feature qw(signatures);

use HBClient::Config;

sub new ( $class, %options ) {
  my $errors = delete $options{errors};
  my $config = delete $options{config};
  if ( $config && keys %options ) {
    die "Choose a config object or configuration options\n";
  }
  $config //= HBClient::Config->new( %options );
  return
      bless {
             datasets   => $config->get( 'maximum_batch_datasets' ),
             operations => $config->get( 'maximum_batch_operations' ),
             errors     => $errors
      }, $class;
}

# Plan by identity without copying manifests. The caller owns the prepared
# rows and can submit each group's ih keys through one verified_batch().
sub plan ( $self, $work ) {
  unless ( ref $work eq 'HASH' ) { die "Expected operations keyed by ih\n"; }
  my ( @batches, %rejected );
  my $current;
  for my $ih ( sort keys %$work ) {
    my $cost  = $work->{$ih};
    my $valid = $ih =~ /\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/;
    unless (    $valid
             && defined $cost
             && !ref $cost
             && $cost =~ /\A[1-9][0-9]*\z/
             && $cost <= 9223372036854775807 )
    {
      my $reason = $valid ? 'Invalid operation count' : 'Invalid ih';
      $rejected{$ih} = $reason;
      if ( $self->{errors} ) {
        $self->{errors}->report(
                                 condition => 'invalid_batch_record',
                                 scope     => 'TORRENT',
                                 operation => 'plan injection',
                                 message   => $reason,
                                 variant   => $reason,
                                 ih        => $valid ? $ih : undef );
      }
      next;
    }

    # Subtract to avoid overflow. An oversized first item exhausts this
    # batch immediately, regardless of how much room the next item needs.
    if (    !$current
         || @{$current->{keys}} >= $self->{datasets}
         || $cost > $self->{operations} - $current->{operations} )
    {
      $current = {
                  keys       => [],
                  operations => 0,
                  oversized  => $cost > $self->{operations} ? 1 : 0};
      push @batches, $current;
    }
    push @{$current->{keys}}, $ih;
    $current->{operations} += $cost;
  }
  return {batches => \@batches, rejected => \%rejected};
}

# Count only prepared changes. An occurrence-only update never pays for
# the existing manifest. Zero means the caller has nothing to submit.
sub required_operations ( $self, $changes ) {
  unless ( ref $changes eq 'HASH' ) { die "Expected prepared changes\n"; }
  my $count = 0;
  for my $table ( keys %$changes ) {
    my $rows = $changes->{$table};
    if ( $table eq 'torrent' && ref $rows eq 'HASH' ) { ++$count; }
    elsif (
            (
                 $table eq 'files'
              || $table eq 'occurrences'
              || $table eq 'announces'
              || $table eq 'domains'
              || $table eq 'tags'
              || $table eq 'tracker_endpoints'
              || $table eq 'tracker_relationships' )
            && ref $rows eq 'ARRAY' )
    {
      $count += @$rows;
    } else {
      die "Unexpected change set\n";
    }
  }
  return $count;
}
1;
