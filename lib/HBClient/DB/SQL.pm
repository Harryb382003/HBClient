package HBClient::DB::Core;
use v5.40;
use common::sense;

use DBI     qw(SQL_BLOB);
use feature qw(signatures);

# Only application tables explicitly described here are accessible. Names in
# prepared statements come from this registry, never from free-form SQL.
my %tables = (
  active_torrent_tags => {
        key         => [qw(ih tag_id)],
        numeric_key => {tag_id => 1},
        immutable   => [],
        fields => [qw(ih tag_id tag exportable source assigned_on modified_on)],
  },
  tags => {
    key         => ['tag_id'],
    generated   => 'tag_id',
    numeric_key => {tag_id => 1},
    immutable   => [qw(source discovered_on)],
    fields      => [
      qw(tag_id tag source status exportable discovered_on modified_on replacement_tag_id)
    ],
    update => 1,
  },
  torrent_tags => {
                key         => [qw(ih tag_id)],
                numeric_key => {tag_id => 1},
                immutable   => [qw(assigned_on)],
                fields => [qw(ih tag_id source status assigned_on modified_on)],
                update => 1,
  },
  domains => {
     key         => ['domain_id'],
     generated   => 'domain_id',
     numeric_key => {domain_id => 1},
     immutable   => [qw(hostname discovered_on)],
     fields      => [
       qw(domain_id hostname status discovered_on last_seen status_changed_on)],
     update => 1,
  },
  domain_replacements => {
    key         => ['replacement_id'],
    generated   => 'replacement_id',
    numeric_key => {replacement_id => 1},
    immutable   => [
      qw(source_domain_id target_domain_id source_context context scope relationship_id tracker_id include_subdomains discovered_on)
    ],
    fields => [
      qw(replacement_id source_domain_id target_domain_id source_context context scope relationship_id tracker_id include_subdomains status discovered_on confirmed_on last_applied)
    ],
    update => 1,
  },
  tracker_imghosts => {
       key         => [qw(tracker_id imghost_id)],
       numeric_key => {tracker_id => 1, imghost_id => 1},
       immutable   => [qw(discovered_on)],
       fields      => [
         qw(tracker_id imghost_id role discovered_on confirmed_on modified_on)],
       update => 1,
  },
  trackers => {
    key         => [qw(tracker_id)],
    generated   => 'tracker_id',
    numeric_key => {tracker_id => 1},
    immutable   => [qw(discovered_on development)],
    fields      => [
      qw(tracker_id name development default_credential_id discovered_on last_seen)
    ],
    update => 1,
  },
  tracker_credentials => {
        key         => [qw(credential_id)],
        generated   => 'credential_id',
        numeric_key => {credential_id => 1},
        immutable   => [qw(tracker_id credential_type discovered_on)],
        fields      => [
          qw(credential_id tracker_id credential_type discovered_on last_seen)],
        update => 1,
  },
  tracker_endpoints => {
    key         => [qw(endpoint_id)],
    generated   => 'endpoint_id',
    numeric_key => {endpoint_id => 1},
    immutable   => [qw(scheme hostname port path_template discovered_on)],
    fields      => [
      qw(endpoint_id tracker_id scheme hostname port path_template status discovered_on last_seen)
    ],
    update => 1,
  },
  torrent_announces => {
                        key         => [qw(hbid field tier position)],
                        numeric_key => {hbid => 1, tier => 1, position => 1},
                        immutable   => [qw()],
                        fields => [qw(hbid field tier position endpoint_id)],
                        update => 1,
  },
  torrent_domains => {
                      key         => [qw(hbid domain_id context)],
                      numeric_key => {hbid => 1, domain_id => 1},
                      immutable   => [],
                      fields => [qw(hbid domain_id context reference_count)],
                      update => 1,
  },
  torrent_tracker_endpoints => {
    key         => [qw(relationship_id endpoint_id)],
    numeric_key => {relationship_id => 1, endpoint_id => 1},
    immutable   => [qw(tracker_id discovered_on)],
    fields      => [
      qw(relationship_id tracker_id endpoint_id tier position status last_result discovered_on last_seen last_attempt last_success)
    ],
    update => 1,
  },
  torrent_trackers => {
    key         => [qw(relationship_id)],
    generated   => 'relationship_id',
    numeric_key => {relationship_id => 1},
    immutable   => [qw(ih discovered_on)],
    fields      => [
      qw(relationship_id ih tracker_id keeper_hbid credential_id status discovered_on last_seen)
    ],
    update => 1,
  },
  volumes => {
    key    => ['volume_uuid'],
    fields => [
      qw(volume_uuid name mount_point filesystem capacity internal removable ejectable discovered_on last_seen)
    ],
    immutable => ['discovered_on'],
    update    => 1
  },
  torrents => {
    key    => [qw(ih)],
    fields => [
      qw(ih ih_v2 name length piece_length meta_version private source total_length file_count piece_count pieces_fingerprint discovered_on)
    ],
    update => 1,
  },
  torrent_occurrences => {
    key         => [qw(hbid)],
    generated   => 'hbid',
    immutable   => ['ih'],
    numeric_key => {hbid => 1},
    fields      => [
      qw(hbid ih md5 volume_uuid path size mtime inode ctime announce_inspected_on domain_inspected_on tag_inspected_on source discovered_on last_seen)
    ],
    update => 1,
  },
  torrent_files => {
    key         => [qw(ih file_index)],
    numeric_key => {file_index => 1},
    fields      => [
      qw(ih file_index path filename path_components length attr pieces_root sha1 symlink_path)
    ],
    blobs => [qw(path_components pieces_root sha1 symlink_path)],
  }, );
for my $definition ( values %tables ) {
  $definition->{allowed} = {map { $_ => 1 } @{$definition->{fields}}};
  $definition->{binary}  = {map { $_ => 1 } @{$definition->{blobs} // []}};
  $definition->{fixed} =
      {map { $_ => 1 }
       ( @{$definition->{immutable} // []}, @{$definition->{key}} )};
}

# Explicit library deletion forgets aliases and individual decisions too.
sub delete_tag ( $self, $id ) {
  return $self->_sql_write(
    sub {
      my $removed =
          $self->{dbh}->do( 'DELETE FROM tags WHERE tag_id=?', undef, $id );
      unless ( $removed == 1 ) { die "Tag missing\n"; }
      return 1;
    } );
}

sub insert ( $self, %args ) {
  return $self->_sql_write(
    sub {
      my ( $table, $definition ) = _sql_table( \%args, qw(records) );
      if ( $table eq 'tracker_credentials' ) {
        die "Use HBClient::Credentials to store credentials\n";
      }
      my $records = $args{records};
      unless ( ref $records eq 'ARRAY' && @$records ) {
        die "Expected a nonempty records array\n";
      }
      my $dbh = $self->{dbh};
      my ( %statements, @identities );
      for my $record ( @$records ) {
        unless ( ref $record eq 'HASH' && keys %$record ) {
          die "Expected a nonempty record hash\n";
        }
        my @fields = sort keys %$record;
        _sql_fields( $definition, \@fields );
        if ( defined $definition->{generated}
             && exists $record->{$definition->{generated}} )
        {
          die "Cannot assign generated key\n";
        }

        # Compile once per column set, even for mixed optional fields.
        my $columns   = join ',', @fields;
        my $statement = $statements{$columns} //=
            $dbh->prepare(   "INSERT INTO $table ($columns) VALUES ("
                           . join( ',', ( '?' ) x @fields )
                           . ') RETURNING '
                           . join( ',', @{$definition->{key}} ) );
        _sql_execute( $statement, $definition, \@fields,
                      [ @$record{@fields} ] );
        my $identity = $statement->fetchrow_hashref;
        unless ( $identity ) { die "Insert returned no identity\n"; }
        $statement->finish;
        push @identities, $identity;
      }
      return \@identities;
    } );
}

# Explicit merge. A suppression on either side wins a collision.
sub merge_tags ( $self, $from, $to ) {
  return $self->_sql_write(
    sub {
      my $dbh = $self->{dbh};
      my ( $count ) =
          $dbh->selectrow_array(
          "SELECT count(*) FROM tags WHERE tag_id IN (?,?) AND status='ACTIVE'",
          undef, $from, $to );
      unless ( $count == 2 ) { die "Expected two distinct active tags\n"; }
      my $now = time;
      $dbh->do(
q{INSERT INTO torrent_tags(ih,tag_id,source,status,assigned_on,modified_on)
 SELECT ih,?,source,status,assigned_on,? FROM torrent_tags WHERE tag_id=?
 ON CONFLICT(ih,tag_id) DO UPDATE SET
 status=CASE WHEN excluded.status='SUPPRESSED' THEN 'SUPPRESSED' ELSE torrent_tags.status END,
 source=CASE WHEN excluded.source='USER' THEN 'USER' ELSE torrent_tags.source END,
 modified_on=excluded.modified_on}, undef, $to, $now, $from );
      $dbh->do( 'DELETE FROM torrent_tags WHERE tag_id=?', undef, $from );
      $dbh->do(
'UPDATE tags SET replacement_tag_id=?,modified_on=? WHERE replacement_tag_id=?',
        undef, $to, $now, $from );
      $dbh->do(
"UPDATE tags SET status='REDIRECTED',replacement_tag_id=?,modified_on=?,exportable=0 WHERE tag_id=?",
        undef, $to, $now, $from );
      return 1;
    } );
}

# Drop only stale positions for this occurrence. The keeper triggers
# reject a refresh that would remove the last supporting endpoint.
sub prune_announces ( $self, $hbid, $positions ) {
  return $self->_sql_write(
    sub {
      my $delete =
          $self->{dbh}->prepare(
'DELETE FROM torrent_announces WHERE hbid=? AND field=? AND tier=? AND position=?'
          );
      for my $row ( @$positions ) {
        $delete->execute( $hbid, @$row{qw(field tier position)} );
      }
      return scalar @$positions;
    } );
}

sub prune_domains ( $self, $hbid, $references ) {
  return $self->_sql_write(
    sub {
      my $delete =
          $self->{dbh}->prepare(
        'DELETE FROM torrent_domains WHERE hbid=? AND domain_id=? AND context=?'
          );
      for my $row ( @$references ) {
        $delete->execute( $hbid, @$row{qw(domain_id context)} );
      }
      return scalar @$references;
    } );
}

sub select ( $self, %args ) {
  my $query = sub {
    my $dbh = $self->{dbh};
    unless ( $dbh ) {
      die $self->{errors}->failure( 'database_closed', "Database closed\n" );
    }
    my ( $table, $definition ) = _sql_table( \%args, qw(fields where) );
    my $fields = $args{fields};
    my $where  = exists $args{where} ? $args{where} : {};
    unless ( ref $fields eq 'ARRAY' && @$fields && ref $where eq 'HASH' ) {
      die "Expected fields array and optional where hash\n";
    }
    _sql_fields( $definition, $fields );
    _sql_fields( $definition, [ keys %$where ] );
    my ( @clauses, @parameters, @values );
    my ( $list_field, @list );
    for my $field ( sort keys %$where ) {
      my $value = $where->{$field};
      if    ( !defined $value ) { push @clauses, "$field IS NULL"; }
      elsif ( ref $value eq 'ARRAY' ) {
        if ( defined $list_field ) { die "Only one list filter per query\n"; }
        $list_field = $field;
        my %seen;
        for my $item ( @$value ) {
          if ( !defined $item || ref $item ) {
            die "Invalid list filter value\n";
          }
          unless ( $seen{$item}++ ) { push @list, $item; }
        }
      } else {
        if ( ref $value ) { die "Invalid filter value\n"; }
        push @clauses,    "$field = ?";
        push @parameters, $field;
        push @values,     $value;
      }
    }
    if ( defined $list_field && !@list ) { return []; }

    # Stay below SQLite's variable ceiling on large inventories. Order chunks
    # by primary key and merge when the filter spans more than one statement.
    my @columns = @$fields;
    my $merge   = @list > 900;
    if ( $merge ) {
      my %requested = map { $_ => 1 } @columns;
      push @columns, grep { !$requested{$_} } @{$definition->{key}};
    }
    my $projection = join ',', @columns;
    my $order      = join ',', @{$definition->{key}};
    my @rows;
    do {
      my @chunk      = splice @list, 0, 900;
      my @conditions = @clauses;
      if ( @chunk ) {
        push @conditions,
            "$list_field IN (" . join( ',', ( '?' ) x @chunk ) . ')';
      }
      my $sql = "SELECT $projection FROM $table";
      if ( @conditions ) { $sql .= ' WHERE ' . join( ' AND ', @conditions ); }
      my $statement = $dbh->prepare( "$sql ORDER BY $order" );
      _sql_execute( $statement, $definition,
                    [ @parameters, ( $list_field ) x scalar @chunk ],
                    [ @values, @chunk ] );
      push @rows, @{$statement->fetchall_arrayref( {} )};
    } while ( @list );
    if ( $merge ) {

      # Distinct filter values can resolve to the same SQLite integer.
      my %seen;
      my $primary   = $definition->{key};
      my %requested = map { $_ => 1 } @$fields;
      @rows = sort {
        my $comparison = 0;
        for my $field ( @$primary ) {
          $comparison =
                $definition->{numeric_key}{$field}
              ? $a->{$field} <=> $b->{$field}
              : $a->{$field} cmp $b->{$field};
          if ( $comparison ) { last; }
        }
        $comparison;
      } grep { !$seen{join "\0", @$_{@$primary}}++ } @rows;
      for my $row ( @rows ) {
        for my $field ( @$primary ) {
          unless ( $requested{$field} ) { delete $row->{$field}; }
        }
      }
    }
    return \@rows;
  };
  if ( $self->in_transaction ) { return $query->(); }
  return $self->{errors}->guard( 'select', $query );
}

sub update ( $self, %args ) {
  return $self->_sql_write(
    sub {
      my ( $table, $definition ) = _sql_table( \%args, qw(where set) );
      unless ( $definition->{update} ) {
        die "Updates disabled for this table\n";
      }
      my ( $where, $set ) = @args{qw(where set)};
      unless ( ref $where eq 'HASH' && ref $set eq 'HASH' && keys %$set ) {
        die "Expected a key and nonempty changes\n";
      }
      my @key = @{$definition->{key}};
      unless ( keys( %$where ) == @key
               && !grep { !defined $where->{$_} || ref $where->{$_} } @key )
      {
        die "Update requires exact primary key\n";
      }
      my @fields = sort keys %$set;
      _sql_fields( $definition, \@fields );
      if ( grep { $definition->{fixed}{$_} } @fields ) {
        die "Cannot update identity\n";
      }
      my $assignments = join ',',     map {"$_ = ?"} @fields;
      my $criteria    = join ' AND ', map {"$_ = ?"} @key;
      my $statement =
          $self->{dbh}
          ->prepare( "UPDATE $table SET $assignments WHERE $criteria RETURNING "
                     . join( ',', @key ) );
      _sql_execute( $statement, $definition,
                    [ @fields,        @key ],
                    [ @$set{@fields}, @$where{@key} ] );
      my $identity = $statement->fetchrow_hashref;
      unless ( $identity ) { die "Update target missing\n"; }
      $statement->finish;
      return $identity;
    } );
}

# Keep plaintext outside the generic SQL interface and verification reports.
sub _acquisition_credentials ( $self ) {
  return $self->{errors}->guard(
    'acquisition credential lookup',
    sub {
      return $self->{dbh}->selectall_arrayref(
        q{
 SELECT tracker_id,credential_id,credential_value FROM tracker_credentials
 WHERE credential_type='passkey'
 }, {Slice => {}} );
    } );
}

sub _effective_credential ( $self, $relationship_id ) {
  return $self->{errors}->guard(
    'credential lookup',
    sub {
      unless ( $self->{dbh} ) { die "Database closed\n"; }
      my ( $value ) = $self->{dbh}->selectrow_array(
        q{
    SELECT c.credential_value FROM torrent_trackers r
    JOIN trackers t USING(tracker_id)
    JOIN tracker_credentials c ON c.tracker_id=r.tracker_id
      AND c.credential_id=coalesce(r.credential_id,t.default_credential_id)
    WHERE r.relationship_id=?
  }, undef, $relationship_id );
      return $value;
    } );
}

sub _sql_execute ( $statement, $definition, $fields, $values ) {
  for my $index ( 0 .. $#$fields ) {
    my $value = $values->[$index];
    if ( ref $value ) { die "SQL parameter must be scalar or undef\n"; }
    if ( $definition->{binary}{$fields->[$index]} ) {
      if ( defined $value && utf8::is_utf8( $value ) ) {
        die "BLOB requires raw bytes\n";
      }
      $statement->bind_param( $index + 1, $value, SQL_BLOB );
    } else {
      $statement->bind_param( $index + 1, $value );
    }
  }
  $statement->execute;
}

sub _sql_fields ( $definition, $fields ) {
  my %seen;
  for my $field ( @$fields ) {
    unless (    defined $field
             && !ref $field
             && $definition->{allowed}{$field}
             && !$seen{$field}++ )
    {
      die "Unknown or duplicate SQL field\n";
    }
  }
}

sub _sql_table ( $args, @allowed ) {
  my %allowed = map { $_ => 1 } ( 'table', @allowed );
  if ( grep { !$allowed{$_} } keys %$args ) {
    die "Unknown SQL option\n";
  }
  my $table = $args->{table};
  unless ( defined $table && !ref $table && exists $tables{$table} ) {
    die "Unknown SQL table\n";
  }
  return ( $table, $tables{$table} );
}

sub _sql_write ( $self, $work ) {

  # An explicit or verified transaction owns its own accounting. A failed
  # child insert must abort that transaction even if a caller catches it.
  if ( $self->in_transaction ) {
    my $state = $self->{transaction_state};
    if ( exists $state->{failure} ) { die $state->{failure}; }
    my $result = eval { $self->_require_writer; $work->() };
    unless ( defined $result ) {
      $state->{failure} = $@;
      die $state->{failure};
    }
    return $result;
  }
  my $result =
      $self->transaction( sub { return {ok => 1, value => $work->()}; },
                          operations => 1 );
  return $result->{value};
}

sub _write_credential ( $self, $tracker_id, $value, $options ) {
  return $self->_sql_write(
    sub {
      unless (    defined $value
               && !ref $value
               && $value =~ /\S/
               && $value !~ /[\x00-\x1f\x7f]/ )
      {
        die "Invalid tracker credential\n";
      }

      # Bound data and driver diagnostics must not escape into transaction logs.
      my $id = eval {
        my $dbh = $self->{dbh};
        local $dbh->{ShowErrorStatement} = 0;
        local $dbh->{PrintError}         = 0;
        local $dbh->{PrintWarn}          = 0;
        my $statement;
        if ( exists $options->{credential_id} ) {
          $statement = $dbh->prepare(
            q{UPDATE tracker_credentials SET credential_value=?,legacy_ref=NULL
        WHERE tracker_id=? AND credential_id=? RETURNING credential_id} );
          $statement->execute( $value, $tracker_id, $options->{credential_id} );
        } else {
          $statement = $dbh->prepare(
q{INSERT INTO tracker_credentials(tracker_id,credential_type,credential_value,discovered_on)
        VALUES (?,?,?,?) RETURNING credential_id} );
          $statement->execute( $tracker_id, $options->{credential_type},
                               $value,      $options->{discovered_on} );
        }
        my ( $saved ) = $statement->fetchrow_array;
        $statement->finish;
        $saved;
      };
      unless ( defined $id ) { die "Tracker credential write failed\n"; }
      return $id;
    } );
}
1;
