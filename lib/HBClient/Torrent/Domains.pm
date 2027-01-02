package HBClient::Torrent::Domains;
use v5.40;
use common::sense;

use feature qw(signatures);

# Snapshot once per scan. Only the keeper planner needs the rules.
sub new ( $class, $db, %options ) {
  my $rows = $db->select( table  => 'domains',
                          fields => [qw(domain_id hostname status)] );
  my %blocked = map { lc( $_->{hostname} ) => 1 }
      grep { $_->{status} eq 'LOST' || $_->{status} eq 'QUARANTINED' } @$rows;
  my %rules;
  unless ( $options{blocks_only} ) {
    my %names = map { $_->{domain_id} => lc( $_->{hostname} ) } @$rows;
    my $records = $db->select(
      table  => 'domain_replacements',
      fields => [
        qw(replacement_id source_domain_id target_domain_id scope relationship_id tracker_id context include_subdomains status)
      ] );
    for my $rule ( @$records ) {
      unless ( $rule->{status} eq 'CONFIRMED' || $rule->{status} eq 'REJECTED' )
      {
        next;
      }
      my $scope = $rule->{scope}
          . ( $rule->{relationship_id} // $rule->{tracker_id} // '' );
      $rule->{target} = $names{$rule->{target_domain_id}};
      push @{$rules{$scope}{$rule->{context}}{$names{$rule->{source_domain_id}}}
      }, $rule;
    }
  }
  return bless {blocked => \%blocked, rules => \%rules}, $class;
}

sub blocked ( $self, $hostname ) {
  my $host = lc $hostname;
  $host =~ s/\.\z//;
  while ( length $host ) {
    if     ( $self->{blocked}{$host} ) { return 1; }
    unless ( $host =~ s/^[^.]+\.// )   { last; }
  }
  return 0;
}

# A block prevents use of the original host, but permits offline comparison
# against a confirmed safe replacement. Never follow ambiguous chains.
sub resolve ( $self, $hostname, %args ) {
  my $host = lc $hostname;
  $host =~ s/\.\z//;
  my $result  = {hostname => $hostname, disposition => 'UNCHANGED'};
  my $context = $args{context} // '';
  if ( $context eq 'ANNOUNCE_LIST' ) { $context = 'ANNOUNCE'; }
  unless ( $context =~ /\A(?:ANNOUNCE|COMMENT|COVER_URL|DESCRIPTION|METADATA)\z/
           && _valid( $host ) )
  {
    return {%$result, disposition => 'BLOCKED'};
  }
  my @scopes;
  if ( defined $args{relationship_id} ) {
    push @scopes, "TORRENT$args{relationship_id}";
  }
  if ( defined $args{tracker_id} ) { push @scopes, "TRACKER$args{tracker_id}"; }
  push @scopes, 'GLOBAL';
  my @contexts = ( $context );
  if ( $context ne 'ANNOUNCE' && $context ne 'METADATA' ) {
    push @contexts, 'METADATA';
  }
  my %used;
  while ( 1 ) {
    my @matches;
SEARCH: for my $scope ( @scopes ) {
      for my $field ( @contexts ) {
        my $rules  = $self->{rules}{$scope}{$field} // next;
        my $parent = $host;
        while ( length $parent ) {
          @matches = grep { $host eq $parent || $_->{include_subdomains} }
              @{$rules->{$parent} // []};
          if ( @matches ) {
            my $prefix =
                substr( $host, 0, length( $host ) - length( $parent ) );
            @matches = map {
              { %$_, destination => $prefix . $_->{target} }
            } @matches;
            last SEARCH;
          }
          unless ( $parent =~ s/^[^.]+\.// ) { last; }
        }
      }
    }
    unless ( @matches ) { last; }
    if     ( grep { $_->{status} eq 'REJECTED' } @matches ) {
      return {%$result, disposition => 'REJECTED'};
    }
    my %targets = map { $_->{destination} => 1 } @matches;
    my $rule    = $matches[0];
    if ( keys %targets > 1 || $used{$rule->{replacement_id}}++ ) {
      return {%$result, disposition => 'AMBIGUOUS'};
    }
    $host = $rule->{destination};
    unless ( _valid( $host ) && !$self->blocked( $host ) ) {
      return {%$result, disposition => 'BLOCKED'};
    }
    $result->{replacement_id} //= $rule->{replacement_id};
  }
  if ( $self->blocked( $host ) ) {
    return {%$result, disposition => 'BLOCKED'};
  }
  if ( defined $result->{replacement_id} ) {
    $result->{disposition} = 'RESOLVED';
    $result->{replacement} = $host;
  }
  return $result;
}

# Limit automatic URL comparisons to credential-free torrent detail links.
# Other paths, userinfo, query parameters and embedded prose require review.
sub resolve_url ( $self, $url, %args ) {
  unless ( ( $args{context} // '' ) eq 'COMMENT'
    && defined $url
    && !ref $url
    && $url =~
    m{\A(https?://)([a-z0-9.-]+)((?::[0-9]{1,5})?/torrents\.php\?id=[0-9]+)\z}ia
      )
  {
    return {disposition => 'DEFERRED'};
  }
  my ( $scheme, $host, $rest ) = ( $1, $2, $3 );
  my $result = $self->resolve( $host, %args );
  if ( $result->{disposition} eq 'RESOLVED' ) {
    $result->{url} = $scheme . $result->{replacement} . $rest;
  } elsif ( $result->{disposition} eq 'UNCHANGED' ) {
    $result->{url} = $url;
  }
  return $result;
}

sub _valid ( $host ) {
  return
         length( $host ) <= 253
      && $host =~ /[a-z]/
      && $host =~
/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*\z/;
}
1;
