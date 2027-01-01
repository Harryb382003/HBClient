package HBClient::Torrent::Domains;
use v5.40;
use common::sense;

use feature qw(signatures);

# Shared with future navigation and redirect checks. Input is a parsed host.
sub lost ( $class, $hostname ) {
  return $hostname =~ /(?:\A|\.)empornium\.is\.?\z/i ? 1 : 0;
}
1;
