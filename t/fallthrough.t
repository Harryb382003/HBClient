use v5.40;
use common::sense;
use feature qw(signatures);
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP;
use HBClient::Errors;

my $root  = tempdir( CLEANUP => 1 );
my $calls = 0;
my $errors = HBClient::Errors->new(
  root     => $root,
  handlers => {
    database_busy => sub ( $event ) {
      ++$calls;
      if ( $event->{variant} eq 'temporary' ) {
        return {handled => 1, action => 'retry_successful'};
      }
      if ( $event->{variant} eq 'exhausted' ) {
        return {
                handled  => 0,
                action   => 'deferred',
                findings => 'retry limit reached'};
      }
      return {};
    }
  } );

# Same condition, message and call site. Only the variant differs.
my @results;
for my $variant (
         qw(temporary exhausted unknown exhausted temporary unknown exhausted) )
{
  push @results,
      $errors->report(
                       condition => 'database_busy',
                       message   => 'database is locked',
                       variant   => $variant );
}
is $calls,                7, 'generic path never repeats a specific action';
is $results[0]{handled},  1, 'explicit resolution';
is $results[0]{dispatch}, 'specific', 'complete bypasses generic';
is $results[1]{handled},  0,          'partial stays unresolved';
is $results[1]{action},   'deferred', 'preserve completed action';
is $results[2]{dispatch}, 'generic',  'unknown variant falls through';
ok !defined $results[2]{action}, 'generic supplies no action';
is $results[5]{count}, 2, 'unknown tally';
is $results[6]{count}, 3, 'partial tally';
open my $dev, '<:raw', "$root/DEV/errors.log" or die $!;
my @samples = map { decode_json( $_ ) } <$dev>;
is_deeply [ map { $_->{variant} } @samples ], [qw(exhausted unknown)],
    'only unresolved variants sampled';
is $samples[0]{findings}, 'retry limit reached', 'findings retained';
is $samples[0]{action},   'deferred',            'action in DEV evidence';
is $samples[0]{message},  'database is locked',  'original failure retained';
is $samples[0]{specific_handler}, 'database_busy',
    'specific handler identified';
open my $primary, '<:raw', "$root/logs/errors.log" or die $!;
my @outcomes = grep { $_->{format} eq 'hbc.handler.v1' }
    map { decode_json( $_ ) } <$primary>;
is scalar @outcomes, 7, 'every outcome recorded';
is_deeply [ map { $_->{handled} } @outcomes ], [ 1, 0, 0, 0, 1, 0, 0 ],
    'resolution independent of log success';
is $outcomes[1]{event_id}, $samples[0]{event_id}, 'paired partial outcome';
is $outcomes[6]{count},    3, 'latest unsampled tally in primary log';
done_testing;
