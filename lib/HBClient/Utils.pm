package HBClient::Utils;
use v5.40;
use common::sense;
use feature  qw(signatures);
use Exporter qw(import);
use POSIX    qw(ceil strftime);

our @EXPORT_OK = qw(human_bytes utc_timestamp);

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
