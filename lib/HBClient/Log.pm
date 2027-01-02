package HBClient::Log;
use v5.40;
use common::sense;

use Fcntl          qw( :DEFAULT :flock O_NOFOLLOW );
use feature        qw( signatures );
use File::Basename qw( dirname );
use File::Spec;
use JSON::PP    ();
use Time::HiRes ();

my $sequence = 0;

sub new ( $class, %options ) {
  my $limit = $options{max_bytes} // 10485760;
  unless ( $limit =~ /\A[1-9][0-9]*\z/ ) { die "Invalid log size\n"; }
  my $root = $options{root};
  if   ( defined $root && -d $root ) { $root = File::Spec->rel2abs( $root ) }
  else                               { $root = undef }
  return bless {root => $root, limit => $limit, seen => {}, order => []},
      $class;
}

# Never serialize request objects, exception objects, environment or call arguments.
# Remove entire URLs because tracker secrets can also be path components.
sub clean ( $text ) {
  return undef unless defined $text;
  return '[omitted]' if ref $text;

  # Suppress the whole diagnostic for structured credential assignments,
  # including multi-line dumps, rather than guessing where the value ends.
  if ( $text =~
       /\b(?:credential_value|legacy_ref|secret_ref)\b["']?\s*(?:[:=]|\s)/i )
  {
    return '[credential details redacted]';
  }
  $text =~ s{(?:https?|udp|ftp|wss?|magnet):[^\s"'<>]+}{[URL redacted]}gi;
  $text =~ s{\b(?:basic|bearer)\s+\S+}{[redacted]}gi;
  $text =~
s{\b(?:authorization|proxy-authorization|set-cookie|cookie|username|(?:api|access|refresh)[_-]?(?:token|key)|token|pass(?:word|wd|key)?|secret(?:_ref)?|legacy_ref|sid|credentials?(?:_value)?|request[_ ]body|response[_ ]body)\b["']?\s*(?:[:=]|\s)\s*[^\r\n]*}{[redacted]}gi;
  $text =~ s{\b[0-9a-z]{32}\b(?=/announce\b)}{[redacted]}gi;
  $text =~ s/[[:cntrl:]]+/ /g;
  return substr( $text, 0, 4096 );
}

# Log command names only. Arbitrary positional arguments can contain secrets.
sub context ( %fields ) {
  my %safe;
  for my $key (
    qw(command operation operation_status category plan batch task volume
    uuid ih md5 decode_us size torrent_name keeper_path destination_path http_code
    attempt errno child_status cause parent_event_id) )
  {
    if ( defined $fields{$key} && !ref $fields{$key} ) {
      $safe{$key} = clean( $fields{$key} );
    }
  }

  for my $key (
    qw(endpoint_id tracker_id credential_id tier position copy_count identity_count)
      )
  {
    my $id = $fields{$key};
    if ( defined $id && !ref $id && $id =~ /\A[0-9]{1,19}\z/ ) {
      $safe{$key} = 0 + $id;
    }
  }
  if ( ( $fields{field} // '' ) =~ /\A(?:announce(?:-list)?|encoding)\z/ ) {
    $safe{field} = $fields{field};
  }

  # Never copy opaque dataset tokens or arbitrary SQL values into logs.
  my $identity = $fields{record_identity};
  if ( ref $identity eq 'HASH' ) {
    for my $field ( qw(ih hbid file_index) ) {
      my $value = $identity->{$field};
      unless ( defined $value && !ref $value ) { next; }
      my $pattern =
          $field eq 'ih'
          ? qr/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/
          : qr/\A[0-9]{1,19}\z/;
      if ( $value =~ $pattern ) { $safe{$field} = $value; }
    }
  }
  return \%safe;
}

sub event_id () {
  my ( $sec, $us ) = Time::HiRes::gettimeofday();
  return sprintf '%d-%06d-%d-%d', $sec, $us, $$, ++$sequence;
}

# Only sample when requested. Paired event and outcome records always persist.
sub write_record ( $self, $destination, $record, %options ) {
  local ( $@, $!, $? );
  my $id      = $record->{event_id} // event_id();
  my $label   = $options{label}     // 'record';
  my $message = clean( $record->{message} // '' );
  unless ( defined $self->{root} && $destination =~ m{\A[\w-]+/[\w-]+[.]log\z} )
  {
    print STDERR "$id $label log failed: $message\n";
    return 0;
  }
  my $summary;
  if ( defined $options{sample} ) {
    my $signature = $options{sample};

    # Bound memory and diagnostic volume. Keep each primary occurrence and
    # periodically sample repeated faults, even for a long-running client.
    unless ( exists $self->{seen}{$signature} ) {
      if ( @{$self->{order}} >= 512 ) {
        my $oldest = shift @{$self->{order}};
        delete $self->{seen}{$oldest};
      }
      push @{$self->{order}}, $signature;
      $self->{seen}{$signature} = {first_seen => time, count => 0};
    }
    $summary              = $self->{seen}{$signature};
    $record->{count}      = ++$summary->{count};
    $record->{first_seen} = $summary->{first_seen};

    if (    $summary->{last_report}
         && time - $summary->{last_report} < 3600
         && $summary->{count} % 100 )
    {
      return 1;
    }
    $record->{occurrences} = $summary->{count} - ( $summary->{reported} // 0 );
  }
  my $file    = "$self->{root}/$destination";
  my $written = eval {
    my $entry = $options{prepare} ? $options{prepare}->( $record ) : {%$record};
    $entry = _sanitize( $entry );
    $entry->{event_id} = $id;
    $entry->{timestamp} //= time;
    my $dir = dirname( $file );
    if ( !-d $dir && !mkdir( $dir, 0700 ) && !-d $dir ) {
      die "could not create log directory $dir: $!\n";
    }
    if ( -l $dir || ( -e $file && !-f $file ) ) {
      die "unsafe log target $file\n";
    }
    my $json  = JSON::PP->new->canonical->utf8;
    my $bytes = $json->encode( $entry );

    # Lock a stable file so simultaneous writers cannot rotate past one another.
    my $lock;
    unless (
         sysopen( $lock, "$file.lock", O_WRONLY | O_CREAT | O_NOFOLLOW, 0600 ) )
    {
      die "Cannot open log lock: $!";
    }
    unless ( flock( $lock, LOCK_EX ) ) {
      die "Cannot lock log: $!";
    }
    if (    -f $file
         && -s $file
         && ( -s $file ) + length( $bytes ) + 1 > $self->{limit} )
    {
      unless ( rename( $file, "$file.1" ) ) {
        die "Cannot rotate log: $!";
      }
    }
    my $output;
    unless (
             sysopen( $output,                                    $file,
                      O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0600 ) )
    {
      die "Cannot open log: $!";
    }
    unless ( print {$output} $bytes, "\n" ) {
      die "Cannot write log: $!";
    }
    unless ( close $output ) {
      die "Cannot close log: $!";
    }
    1;
  };
  unless ( $written ) {
    print STDERR "$id $label log failed: $message\n";
    return 0;
  }
  if ( $summary ) {
    $summary->{last_report} = time;
    $summary->{reported}    = $summary->{count};
  }
  return 1;
}

# Apply the same boundary to nested DEV and handler-provided fields.
sub _sanitize ( $node ) {
  if ( ref $node eq 'HASH' ) {
    my %safe;
    for my $key ( keys %$node ) {
      if ( $key =~
/\A(?:credentials?|credential_value|legacy_ref|secret(?:_ref)?|passkey|password|token|authorization|cookie|url|announce|announce-list)\z/i
          )
      {
        next;
      }
      $safe{$key} = _sanitize( $node->{$key} );
    }
    return \%safe;
  }
  if ( ref $node eq 'ARRAY' ) {
    return [ map { _sanitize( $_ ) } @$node ];
  }
  unless ( defined $node ) { return undef; }
  my $safe = clean( $node );
  if ( ref $node || $safe ne $node ) { return $safe; }
  return $node;
}
1;
