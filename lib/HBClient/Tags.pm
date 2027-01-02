package HBClient::Tags;
use v5.40;
use common::sense;

use feature qw(signatures);

sub new ( $class, $db ) { return bless {db => $db}, $class; }

# A deliberate reapplication is the only way to undo individual suppression.
sub assign ( $self, $ih, $id ) {
  my $db = $self->{db};
  return $db->transaction(
    sub {
      my $tag = $db->select(
                             table  => 'tags',
                             fields => ['status'],
                             where  => {tag_id => $id}
      )->[0];
      unless ( $tag && $tag->{status} eq 'ACTIVE' ) {
        die "Expected active tag\n";
      }
      my $key = {ih => $ih, tag_id => $id};
      my $existing = $db->select(
                                  table  => 'torrent_tags',
                                  fields => ['status'],
                                  where  => $key );
      if ( @$existing ) {
        $db->update(
              table => 'torrent_tags',
              where => $key,
              set => {status => 'ACTIVE', source => 'USER', modified_on => time}
        );
      } else {
        $db->insert( table   => 'torrent_tags',
                     records => [ {%$key, assigned_on => time} ] );
      }
      return {ok => 1};
    },
    operations => 1 );
}

sub create ( $self, $tag, %options ) {
  return
      $self->{db}->insert(
                           table   => 'tags',
                           records => [
                                        {
                                         tag           => $tag,
                                         discovered_on => time,
                                         exportable => $options{exportable} // 0
                                        }
                           ]
  )->[0]{tag_id};
}

# Project integer references as decimal labels without changing the original
# type or rounding large integers. Never coerce digit-only strings to numbers.
sub label ( $class, $value ) {
  if ( ref $value eq 'SCALAR' ) { return $$value; }
  return $value;
}

sub remove ( $self, $ih, $id ) {
  return
      $self->{db}->update(
                           table => 'torrent_tags',
                           where => {ih => $ih, tag_id => $id},
                           set => {status => 'SUPPRESSED', modified_on => time}
      );
}

# Preserve the canonical ID and every assignment. The previous spelling
# remains reserved so that an old torrent cannot undo the rename.
sub rename ( $self, $id, $name ) {
  my $db = $self->{db};
  return $db->transaction(
    sub {
      my $tag = $db->select(
                             table  => 'tags',
                             fields => [qw(tag status source)],
                             where  => {tag_id => $id}
      )->[0];
      unless ( $tag && $tag->{status} ne 'REDIRECTED' ) {
        die "Expected canonical tag\n";
      }
      my $now = time;
      $db->update(
                   table => 'tags',
                   where => {tag_id => $id},
                   set   => {tag    => $name, modified_on => $now} );
      $db->insert(
                   table   => 'tags',
                   records => [
                                {
                                 tag                => $tag->{tag},
                                 source             => $tag->{source},
                                 status             => 'REDIRECTED',
                                 replacement_tag_id => $id,
                                 discovered_on      => $now}
                   ] );
      return {ok => 1};
    },
    operations => 1 );
}

sub set_exportable ( $self, $id, $value ) {
  return
      $self->{db}->update(
                           table => 'tags',
                           where => {tag_id     => $id},
                           set   => {exportable => $value, modified_on => time}
      );
}

sub set_suppressed ( $self, $id, $suppress ) {
  unless ( defined $suppress && $suppress =~ /\A[01]\z/ ) {
    die "Invalid suppression option\n";
  }
  return
      $self->{db}->update(
     table => 'tags',
     where => {tag_id => $id},
     set => {status => $suppress ? 'SUPPRESSED' : 'ACTIVE', modified_on => time}
      );
}
1;
