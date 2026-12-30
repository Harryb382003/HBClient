package HBClient::DB::Core;
use v5.40;
use common::sense;

use feature    qw(signatures);
use List::Util qw(max);

# Part of HBClient::DB::Core. Load through HBClient::DB::Core for the shared writer and locks.

sub database_status ( $self ) {
  return $self->{errors}->guard(
    'database status',
    sub {
      my $plan       = $self->_maintenance_plan;
      my $dbh        = $self->{dbh};
      my $validation = $self->_validate( $dbh );
      my $writer     = $self->{application_lock} && $self->{owner_pid} == $$;
      my $external =
          -e "$self->{root}/hbclient.db.review"
          ? 'review required'
          : 'not checked';
      if ( $writer ) {
        if    ( $self->{incident} ) { $external = 'review required'; }
        elsif ( !$self->in_transaction ) {
          $self->_check_external( $dbh );
          $external = 'unchanged';
        }
      }

      # A missing backup volume must not hide the state of the database.
      my $backup = eval { $self->_backup_status( $dbh ) };
      unless ( $backup ) {
        my $failure = $@;
        $backup = {
                   level  => 'unknown',
                   reason => ref( $failure ) eq 'HASH'
                   ? $failure->{condition}
                   : 'backup_failed'};
      }
      return {
              %$validation, %$plan,
              quick_check      => 'ok',
              writer_owned     => $writer ? 1 : 0,
              external_changes => $external,
              storage => $self->{storage}->status( path => $self->{root} ),
              backup  => $backup};
    } );
}

sub maintenance_status ( $self ) {
  return $self->{errors}->guard(
    'maintenance status',
    sub {
      my $plan = $self->_maintenance_plan;

      # SQLite can reject even the debug preview under query_only.
      # Distinguish unavailable (undef) from a successful empty preview.
      $plan->{optimize_candidates} = undef;
      if (    $self->{application_lock}
           && $self->{owner_pid} == $$
           && !$self->{incident}
           && !$self->in_transaction )
      {
        $self->_check_external( $self->{dbh} );
        $plan->{optimize_candidates} =
            $self->{dbh}->selectcol_arrayref( 'PRAGMA main.optimize=0x10003' );
      }
      for my $operation ( qw(optimize vacuum) ) {
        $plan->{$operation} =
            $self->{storage}->assess( path     => $self->{root},
                                      required => $plan->{$operation . '_bytes'}
            );
      }
      return $plan;
    } );
}

sub optimize ( $self ) {
  return $self->_maintain( 'optimize' );
}

sub vacuum ( $self ) {
  return $self->_maintain( 'vacuum' );
}

sub _maintain ( $self, $operation ) {
  return $self->{errors}->guard(
    $operation,
    sub {
      $self->_require_writer;
      my $dbh = $self->{dbh};
      if ( $self->in_transaction || !$dbh->sqlite_get_autocommit ) {
        die $self->{errors}->failure( 'transaction_active',
                               "Cannot run $operation during a transaction\n" );
      }
      $self->_check_external( $dbh );
      my $plan     = $self->_maintenance_plan;
      my $required = $plan->{$operation . '_bytes'};
      if ( $operation eq 'vacuum' ) {

        # SQLite owns the VACUUM transaction. Validate first, then recheck
        # capacity and writer identity immediately before the rebuild.
        $self->_validate( $dbh, 1 );
        $self->_require_profile_space( $operation, $required );
        $self->_check_external( $dbh );
        $dbh->do( 'VACUUM main' );
        $self->_check_external( $dbh );
        $self->_validate( $dbh, 1 );
      } else {
        $self->_require_profile_space( $operation, $required );
        $self->_transaction(
          $dbh,
          sub {
            $dbh->do( 'PRAGMA main.optimize=0x10002' );
            my $growth =
                max( 0, _database_bytes( $dbh ) - $plan->{current_bytes} );
            $self->_require_profile_space( $operation, $growth );
            return {ok => 1};
          } );
      }
      my $after = _database_bytes( $dbh );
      return {
              ok              => 1,
              operation       => $operation,
              required_bytes  => $required,
              before_bytes    => $plan->{current_bytes},
              after_bytes     => $after,
              reclaimed_bytes => max( 0, $plan->{current_bytes} - $after )};
    } );
}

# Free pages are reusable. With WAL a smaller logical image does not
# guarantee the filesystem has already recovered those bytes.
sub _maintenance_plan ( $self ) {
  my $dbh = $self->{dbh};
  unless ( $dbh ) {
    die $self->{errors}->failure( 'database_closed', "Database closed\n" );
  }
  my ( $page_size ) = $dbh->selectrow_array( 'PRAGMA main.page_size' );
  my ( $pages )     = $dbh->selectrow_array( 'PRAGMA main.page_count' );
  my ( $free )      = $dbh->selectrow_array( 'PRAGMA main.freelist_count' );
  my ( $mode )      = $dbh->selectrow_array( 'PRAGMA main.journal_mode' );
  my ( $objects ) = $dbh->selectrow_array(
      q{SELECT count(*) FROM main.sqlite_schema WHERE type IN ('table','index')}
  );

  # Estimate statistics storage at one page per table/index plus two
  # fixed pages, doubled for the journal. Recheck actual growth at commit.
  return {
          current_bytes  => $pages * $page_size,
          page_size      => $page_size,
          page_count     => $pages,
          journal_mode   => $mode,
          free_pages     => $free,
          reusable_bytes => $free * $page_size,
          optimize_bytes => 2 * ( $objects + 2 ) * $page_size,
          vacuum_bytes   => 2 * $pages * $page_size,};
}
1;
