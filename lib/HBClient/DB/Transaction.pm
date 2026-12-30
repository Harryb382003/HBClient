package HBClient::DB::Core;
use v5.40;
use common::sense;

use feature qw(signatures);

# Part of HBClient::DB::Core. Load through HBClient::DB::Core for the shared writer and locks.

sub in_transaction ( $self ) {
  return defined $self->{transaction_state} ? 1 : 0;
}

sub savepoint ( $self, $work, %options ) {
  my $state = $self->{transaction_state};
  unless ( $state ) {
    return $self->{errors}->guard(
      'savepoint',
      sub {
        die $self->{errors}->failure( 'transaction_required',
                                 "Savepoint requires an active transaction\n" );
      } );
  }
  if ( exists $state->{failure} ) { die $state->{failure}; }
  my $dbh  = $state->{dbh};
  my $name = 'hbc_' . ++$state->{sequence};
  my $result;
  my $completed = eval {
    $dbh->do( "SAVEPOINT $name" );
    $result = $work->();
    if ( exists $state->{failure} ) { die $state->{failure}; }
    $self->_validate_result( $result );
    unless ( $result->{ok} ) {
      $dbh->do( "ROLLBACK TO $name" );
    } elsif ( keys %options ) {
      $self->_record_operations( $dbh, %options );
    }

    # ROLLBACK TO leaves this savepoint on the SQLite stack.
    $dbh->do( "RELEASE $name" );
    1;
  };
  unless ( $completed ) {

    # Even if application code catches this exception, the batch cannot commit.
    $state->{failure} //= $@;
    die $state->{failure};
  }
  return $result;
}

sub transaction ( $self, $work, %options ) {
  if ( $self->in_transaction ) {
    return $self->savepoint( $work, %options );
  }
  return $self->{errors}->guard(
    'transaction',
    sub {
      $self->_require_writer;
      return $self->_transaction( $self->{dbh}, $work, %options );
    } );
}

# Database methods declare logical work. SQLite row counts include children
# and bookkeeping, so they cannot tell us how many operations to count.
sub _record_operations ( $self, $dbh, %options ) {
  my $operations = $options{operations};
  if ( keys( %options ) != 1 || !exists $options{operations} ) {
    die $self->{errors}->failure( 'options_invalid',
                            "Expected operations as the transaction option\n" );
  }
  unless (    defined $operations
           && !ref $operations
           && $operations =~ /\A(?:0|[1-9][0-9]*)\z/
           && $operations <= 9223372036854775807 )
  {
    die $self->{errors}->failure( 'options_invalid',
                           "Expected a nonnegative integer operation count\n" );
  }
  if ( $operations ) {
    my $updated = $dbh->do(
'UPDATE backup_state SET operation_count=operation_count+? WHERE singleton=1',
      undef, $operations );
    unless ( $updated == 1 ) {
      die $self->{errors}
          ->failure( 'backup_state_invalid', "Missing backup state\n" );
    }
  }
}

# Initialization already has an error boundary and may use a staged handle.
# Keep one owner for commit, rollback and the original failure.
sub _transaction ( $self, $dbh, $work, %options ) {
  local $self->{transaction_state} = {dbh => $dbh, sequence => 0};
  my $state = $self->{transaction_state};
  my $result;
  my $completed = eval {
    $dbh->begin_work;

    # DBD::SQLite defers BEGIN until the first statement. Materialize it
    # before a first nested SAVEPOINT can become the outer transaction.
    $dbh->selectrow_array( 'SELECT 1' );
    unless ( $self->{staging} ) { $self->_check_external( $dbh ); }
    $result = $work->();
    if ( exists $state->{failure} ) { die $state->{failure}; }
    $self->_validate_result( $result );
    if ( $dbh->sqlite_get_autocommit ) {
      die "SQLite transaction ended unexpectedly\n";
    }
    if ( $result->{ok} ) {
      if ( keys %options ) {
        $self->_record_operations( $dbh, %options );
      }
      unless ( $dbh->commit ) { die "Commit returned false\n"; }
    }
    1;
  };
  my $failure = $@;
  if ( $completed && $result->{ok} ) { return $result; }

  # A deliberate rejection rolls back too, but is returned to the caller.
  $failure = $state->{failure} // $failure;

  # A failed deferred constraint can reset DBI AutoCommit while SQLite
  # still has pending writes. In that case DBI rollback would be a no-op.
  if ( !$dbh->{AutoCommit} || !$dbh->sqlite_get_autocommit ) {
    my $rolled_back = eval {
      if     ( $dbh->{AutoCommit} ) { $dbh->do( "ROLLBACK" ); }
      elsif  ( !$dbh->rollback )    { die "Rollback returned false\n"; }
      unless ( $dbh->sqlite_get_autocommit ) {
        die "SQLite rollback incomplete\n";
      }
      1;
    };
    unless ( $rolled_back ) {
      my $secondary = "$@";
      delete $self->{dbh};
      eval { $dbh->disconnect };
      delete $self->{application_lock};
      delete $self->{owner_pid};
      my $cause =
            $completed             ? 'record rejected'
          : ref $failure eq 'HASH' ? $failure->{message}
          :                          "$failure";
      eval {
        $self->{errors}->report(
                                 condition => 'rollback_failed',
                                 operation => 'rollback',
                                 message   => $secondary,
                                 cause     => $cause );
      };
      if ( $completed ) { die $secondary; }
    }
  }
  unless ( $completed ) { die $failure; }
  return $result;
}

sub _validate_result ( $self, $result ) {
  unless (    ref $result eq 'HASH'
           && defined $result->{ok}
           && !ref $result->{ok}
           && $result->{ok} =~ /\A[01]\z/ )
  {
    die "Expected transaction result with ok set to 0 or 1\n";
  }
}
1;
