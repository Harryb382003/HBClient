package HBClient::Utils;
use v5.40;
use common::sense;

use Exporter qw(import);
use feature  qw(signatures);
use POSIX    qw(ceil strftime);

our @EXPORT_OK = qw(human_bytes utc_timestamp duration_seconds);

# A bare zero disables a trigger. Other durations require a unit.
sub duration_seconds ( $duration ) {
  my %factor = ( s => 1, m => 60, h => 3600, d => 86400, w => 604800 );
  if ( defined $duration && !ref $duration && $duration eq '0' ) { return 0; }
  unless (    defined $duration
           && !ref $duration
           && $duration =~ /\A([1-9][0-9]*)([smhdw])\z/ )
  {
    die "Expected 0 or a positive duration in s, m, h, d or w\n";
  }
  my ( $count, $unit ) = ( $1, $2 );
  my $seconds = $count * $factor{$unit};
  if ( $seconds > 9223372036854775807 ) { die "Duration out of range\n"; }
  return $seconds;
}

# Round a minimum space request upward so the displayed amount is sufficient.
sub human_bytes ( $bytes, %options ) {
  unless ( defined $bytes && !ref $bytes && $bytes =~ /\A[0-9]+\z/ ) {
    die "Expected a nonnegative byte count\n";
  }
  if ( $bytes < 1024 ) { return "$bytes B"; }
  my @units = qw(B KiB MiB GiB TiB PiB EiB);
  my $unit  = 0;
  while ( $bytes >= 1024 && $unit < $#units ) {
    $bytes /= 1024;
    ++$unit;
  }
  if ( $options{minimum} ) { $bytes = ceil( $bytes * 100 ) / 100; }
  return sprintf( '%.2f %s', $bytes, $units[$unit] );
}

sub utc_timestamp ( $epoch ) {
  unless ( defined $epoch && !ref $epoch && $epoch =~ /\A-?[0-9]+\z/ ) {
    die "Expected whole epoch seconds\n";
  }
  my @utc = gmtime $epoch;
  unless ( @utc ) { die "Epoch out of range\n"; }
  return strftime( '%Y-%m-%dT%H:%M:%SZ', @utc );
}
1;
