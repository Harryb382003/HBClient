use v5.40;
use common::sense;

use File::Temp qw(tempdir);
use Test::More;

use HBClient::Config;
use HBClient::Errors;
use HBClient::Injector::Batch;

local $ENV{HOME} = tempdir( CLEANUP => 1 );

my $root    = tempdir( CLEANUP => 1 );
my $default = HBClient::Injector::Batch->new;
my @ids     = map { sprintf '%040x', $_ } 1 .. 101;
my %small   = map { $_ => 1 } @ids;
my $result  = $default->plan( \%small );
is_deeply [ map { scalar @{$_->{keys}} } @{$result->{batches}} ], [ 100, 1 ],
    'dataset cap';
is_deeply [ map { @{$_->{keys}} } @{$result->{batches}} ], \@ids,
    'deterministic order and no lost work';
my %cost;
@cost{@ids[ 0 .. 6 ]} = ( 5000, 5000, 1, 10001, 1000000, 10000, 1 );
$result = $default->plan( \%cost );
is_deeply [ map { [ $_->{operations}, $_->{oversized}, scalar @{$_->{keys}} ] }
            @{$result->{batches}} ],
    [
      [ 10000,   0, 2 ],
      [ 1,       0, 1 ],
      [ 10001,   1, 1 ],
      [ 1000000, 1, 1 ],
      [ 10000,   0, 1 ],
      [ 1,       0, 1 ]
    ],
    'exact limits and consecutive oversized torrents';
is_deeply $default->plan( {} )->{batches}, [], 'empty input';
is $default->required_operations( {occurrences => [ {hbid => 354} ]} ), 1,
    'known manifest costs nothing';
is $default->required_operations(
       {torrent => {}, occurrences => [ {}, {} ], files => [ {}, {}, {} ]} ), 6,
    'all intended rows';
is $default->required_operations( {files => []} ), 0, 'nothing to submit';
eval { $default->required_operations( {unrecognized => []} ) };
like $@, qr/Unexpected/, 'unknown operations cannot silently undercount';
open my $file, '>', "$root/.hbclientrc" or die $!;
print $file
    "[injector]\nmaximum_batch_datasets = 2\nmaximum_batch_operations = 5\n";
close $file or die $!;
my $builder =
    HBClient::Injector::Batch->new(
          config => HBClient::Config->new( config_path => "$root/.hbclientrc" ),
          errors => HBClient::Errors->new( root        => $root ) );
my %custom;
@custom{@ids[ 0 .. 5 ]} = ( 1, 1, 3, 3, 6, 2 );
$result = $builder->plan( \%custom );
is_deeply [ map { $_->{operations} } @{$result->{batches}} ],
    [ 2, 3, 3, 6, 2 ], 'both profile limits enforced';
my $v2 = 'b' x 64;
$result = $builder->plan(
       {$v2 => 1, 'A' x 40 => 1, $ids[0] => -1, $ids[1] => 0, $ids[2] => 1.5} );
is scalar keys %{$result->{rejected}}, 4,
    'invalid records rejected individually';
is_deeply $result->{batches}[0]{keys}, [$v2], 'v2 accepted';
ok -s "$root/logs/errors.log", 'invalid records logged';

for my $setting ( qw(maximum_batch_operations maximum_batch_datasets) ) {
  for my $bad ( 0, -1, 1.5, 'bad', undef ) {
    eval { HBClient::Injector::Batch->new( $setting => $bad ) };
    like $@, qr/positive integer/, "$setting requires positive integer";
  }
}
done_testing;
