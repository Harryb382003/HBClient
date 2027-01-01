use v5.40;
use common::sense;
use feature qw(signatures);
use Test::More;
use File::Temp qw(tempdir);
use HBClient::DB::Core;

local $ENV{HOME} = tempdir( CLEANUP => 1 );

# Measure the actual number of snapshots at each simulated capacity probe.
# The first probe after retirement must see the survivors before publication.
for my $case (
  qw(normal warning recover insufficient unchanged disabled floor higher corrupt replacement_failed)
    )
{
  subtest $case => sub {
    my $root      = tempdir( CLEANUP => 1 );
    my $capacity  = 100000000;
    my $available = $capacity;
    my $reclaimed = 0;
    my @paths;
    my $count   = $case eq 'floor' ? 2 : $case eq 'unchanged' ? 4 : 3;
    my %options = ( backup_qty => $count );
    if ( $case eq 'disabled' ) { $options{early_rotation}   = 0 }
    if ( $case eq 'higher' )   { $options{minimum_retained} = 3 }
    my $db = HBClient::DB::Core->new(
      root => $root,
      %options,
      space_probe => sub {
        my $freed = @paths && !-e $paths[0] ? $reclaimed : 0;
        return ( $capacity, $available + $freed );
      } );
    $db->initialize( create => 1 );
    for ( 1 .. $count ) { push @paths, $db->backup }
    my $before = $db->backup_status;
    $available = $before->{execution_bytes} - 1;
    $reclaimed = $before->{current_bytes};
    if ( $case eq 'unchanged' )    { $reclaimed = 0 }
    if ( $case eq "normal" )       { $available = $capacity; $reclaimed = 0 }
    if ( $case eq 'warning' )      { $available = $before->{execution_bytes} }
    if ( $case eq 'insufficient' ) { $available = $before->{reserve_bytes} - 1 }

    if ( $case eq 'corrupt' ) {
      my $writer = DBI->connect( "dbi:SQLite:dbname=$paths[1]", '', '',
                                 {RaiseError => 1} );
      $writer->do( 'DELETE FROM schema_migrations' );
      $writer->disconnect;
    }
    my $warnings = '';
    local $SIG{__WARN__} = sub { $warnings .= shift };
    my ( $new, $error );
    if ( $case eq 'replacement_failed' ) {
      no warnings 'redefine';
      local *DBI::db::sqlite_backup_to_file =
          sub { die "simulated write failure\n" };
      $new   = eval { $db->backup };
      $error = $@;
    } else {
      $new   = eval { $db->backup };
      $error = $@;
    }
    my @after = @{$db->backup_status->{backups}};
    if ( $case =~ /^(recover|unchanged|replacement_failed)$/ ) {
      like $warnings, qr/Early backup rotation/, 'early retirement reported';
      ok !-e $paths[0], 'oldest retired';
      for my $survivor ( @paths[ 1 .. $#paths ] ) {
        ok -f $survivor, 'survivor retained';
      }
      open my $log, '<', "$root/logs/errors.log" or die $!;
      like join( '', <$log> ), qr/"operation":"early rotation"/,
          'persistent warning';
    } else {
      unlike $warnings, qr/Early backup rotation/, 'no early retirement';
    }
    if ( $case =~ /^(recover|normal|warning)$/ ) {
      is $error, '', 'successful backup';
      ok defined $new && -f $new, 'replacement published';
      is_deeply \@after, [ $paths[1], $paths[2], $new ], 'rotation complete';
    } elsif ( $case eq 'unchanged' || $case eq 'replacement_failed' ) {
      like $error, qr/Not enough space|simulated write failure/,
          'failure propagated';
      is scalar @after, $count - 1, 'only one retired';
    } else {
      like $error, qr/Not enough space|could not be verified/,
          'rotation refused';
      is_deeply \@after, \@paths, 'all snapshots preserved';
    }
  };
}
done_testing;
