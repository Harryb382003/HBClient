use v5.40;
use common::sense;
use feature qw(signatures);
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP;
use HBClient::Log;

my $root = tempdir( CLEANUP => 1 );
my $log  = HBClient::Log->new( root => $root );
ok $log->write_record( 'logs/activity.log', {action => 'started'} ),
    'independent operational log';
ok !$INC{'HBClient/Errors.pm'},          'logging does not load Errors';
ok !$INC{'HBClient/DEV/Diagnostics.pm'}, 'logging does not load DEV';
open my $activity, '<:raw', "$root/logs/activity.log" or die $!;
my $entry = decode_json( scalar <$activity> );
ok $entry->{timestamp} && $entry->{event_id}, 'log assigns time and identity';
is $entry->{action}, 'started', 'application record retained';

require HBClient::Errors;
my $errors   = HBClient::Errors->new( root => $root );
my $expected = grep { !ref( $_ ) && -f "$_/HBClient/DEV/Diagnostics.pm" } @INC;
my $result   = $errors->report( message => 'first diagnosis' );
ok $result->{logged} && !$result->{handled}, 'diagnostic succeeds';
open my $diagnostics, '<:raw', "$root/DEV/errors.log" or die $!;
my $report = decode_json( scalar <$diagnostics> );
is $report->{event_id}, $result->{event_id}, 'same identity across logs';
ok $report->{todo} && $report->{environment}{perl}, 'core diagnosis present';

if ( $expected ) {
  ok $INC{'HBClient/DEV/Diagnostics.pm'}, 'optional provider loaded';
  if ( -d '.git' && -x '/usr/bin/git' ) {
    like $report->{environment}{commit}, qr/^[0-9a-f]{40,64}$/, 'Git commit';
    like $report->{environment}{working_tree}, qr/^(clean|modified)$/,
        'Git status';
  }
  no warnings 'redefine';
  local *HBClient::DEV::Diagnostics::environment = sub { die "unavailable" };
  my $fallback = $errors->report( message => 'second diagnosis' );
  ok $fallback->{logged} && !$fallback->{handled},
      'provider failure preserves core diagnostic';
  my $second = decode_json( scalar <$diagnostics> );
  is $second->{environment}{dev_enrichment}, 'unavailable',
      'enrichment failure marked';
} else {
  ok !$INC{'HBClient/DEV/Diagnostics.pm'}, 'no development dependency';
  ok !exists $report->{environment}{commit}
      && !exists $report->{environment}{working_tree}, 'no Git fields';
}
done_testing;
