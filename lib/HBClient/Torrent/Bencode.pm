package HBClient::Torrent::Bencode;
use v5.40;
use common::sense;

use Digest::MD5 qw(md5_hex);
use Digest::SHA qw(sha1_hex sha256_hex);
use feature     qw(signatures);

# Require octets so pos() gives byte offsets. Raw integers use scalar
# references to preserve their type even alongside digit-only filenames.
sub decode ( $class, $bytes, %options ) {
  my $mode    = $options{mode}      // 'shallow';
  my $limit   = $options{max_depth} // 48;
  my $result  = {mode => $mode};
  my $success = eval {
    unless ( defined $bytes && !ref $bytes && !utf8::is_utf8( $bytes ) ) {
      die "Expected raw bytes\n";
    }
    unless ( $mode eq 'shallow' || $mode eq 'deep' ) {
      die "Unknown decode mode\n";
    }
    unless ( $limit =~ /\A[1-9][0-9]?\z/ && $limit <= 48 ) {
      die "Invalid nesting limit\n";
    }
    local $_ = $bytes;
    pos() = 0;
    unless ( /\Gd/gc ) { die "Expected metainfo dictionary\n"; }
    my $context = {limit => $limit, deep => $mode eq 'deep'};
    my $outer   = _dictionary( $context, 1, 1 );
    unless ( pos() == length() )         { die "Trailing data\n"; }
    unless ( defined $context->{start} ) { die "Missing info dictionary\n"; }
    my $raw = substr( $_, $context->{start}, $context->{length} );
    my $v2  = $context->{v2};
    my $v1  = !$v2 || $context->{pieces};
    $result->{info_offset} = $context->{start};
    $result->{info_length} = $context->{length};
    $result->{ih}          = $v1 ? sha1_hex( $raw ) : sha256_hex( $raw );
    if ( $v2 && $v1 ) { $result->{ih_v2} = sha256_hex( $raw ); }
    $result->{outer} = $outer;

    if ( defined $context->{source} ) {
      $result->{info_source} = $context->{source};
    }

    if ( $context->{deep} ) {
      my $info = delete $outer->{info};
      $result->{info} = $info;

      # Materialize the manifest only after the caller requests deep processing.
      my $name = $info->{name};
      unless ( defined $name && !ref $name && length $name ) {
        die "Invalid torrent name\n";
      }
      my $piece = $info->{'piece length'};
      unless (    ref $piece eq 'SCALAR'
               && $$piece > 0
               && $$piece <= 9223372036854775807 )
      {
        die "Invalid piece length\n";
      }
      my $piece_length = 0 + $$piece;
      my @entries;
      my %roots;
      if ( $v2 ) {
        unless ( $piece_length >= 16384
                 && !( $piece_length & ( $piece_length - 1 ) ) )
        {
          die "Invalid v2 piece length\n";
        }
        my @pending = ( [ $info->{'file tree'}, [] ] );
        while ( @pending ) {
          my ( $node, $parts ) = @{pop @pending};
          unless ( ref $node eq 'HASH' && keys %$node ) {
            die "Invalid file tree\n";
          }
          if ( exists $node->{''} ) {
            my $leaf = $node->{''};
            unless ( @$parts && keys( %$node ) == 1 && ref $leaf eq 'HASH' ) {
              die "Invalid file leaf\n";
            }
            $roots{join '/', @$parts} = $leaf;
            unless ( $v1 ) { push @entries, {%$leaf, path => $parts}; }
          } else {
            for my $key ( reverse sort keys %$node ) {
              if ( $key eq '.' || $key eq '..' || $key =~ m{[/\x00]} ) {
                die "Invalid tree component\n";
              }
              push @pending, [ $node->{$key}, [ @$parts, $key ] ];
            }
          }
        }
      }
      if ( $v1 ) {
        if ( exists $info->{files} ) {
          if ( exists $info->{length} ) { die "Conflicting file layouts\n"; }
          unless ( ref $info->{files} eq 'ARRAY' && @{$info->{files}} ) {
            die "Invalid files list\n";
          }
          @entries = @{$info->{files}};
        } else {
          push @entries,
              {
               path   => [$name],
               length => $info->{length},
               attr   => $info->{attr},
               sha1   => $info->{sha1}};
        }
      }
      my ( $total, $count, $stream, $v2_pieces ) = ( 0, 0, 0, 0 );
      my @files;
      for my $entry ( @entries ) {
        unless (    ref $entry eq 'HASH'
                 && ref $entry->{path} eq 'ARRAY'
                 && @{$entry->{path}} )
        {
          die "Invalid manifest entry\n";
        }
        my $parts      = $entry->{path};
        my $components = 'l';
        for my $part ( @$parts ) {
          if (   !defined $part
               || ref $part
               || !length( $part )
               || $part =~ m{[/\x00]}
               || $part eq '.'
               || $part eq '..' )
          {
            die "Invalid path component\n";
          }
          $components .= length( $part ) . ':' . $part;
        }
        my $size = $entry->{length};
        unless (    ref $size eq 'SCALAR'
                 && $$size >= 0
                 && $$size <= 9223372036854775807 - $stream )
        {
          die "Invalid file length\n";
        }
        my $length = 0 + $$size;
        my $path   = join '/', @$parts;
        my $attr   = $entry->{attr} // '';
        if ( ref $attr ) { die "Invalid file attributes\n"; }
        $stream += $length;
        my $root;
        unless ( $attr =~ /p/ ) {
          $total += $length;
          ++$count;
          if ( $v2 ) {
            my $leaf     = delete $roots{$path};
            my $expected = $leaf->{length};
            unless ( ref $expected eq 'SCALAR' && $$expected == $length ) {
              die "Inconsistent file tree\n";
            }
            $root = $leaf->{'pieces root'};
            if ( $length
                 && ( !defined $root || ref $root || length( $root ) != 32 ) )
            {
              die "Invalid pieces root\n";
            }
            if ( !$length && defined $root ) {
              die "Unexpected empty file root\n";
            }
            if (
                 $length > $piece_length
                 && ( ref $outer->{'piece layers'} ne 'HASH'
                      || !exists $outer->{'piece layers'}{$root} ) )
            {
              $result->{missing_piece_layers} = 1;
            }
            if ( $length ) {
              use integer;
              $v2_pieces += 1 + ( $length - 1 ) / $piece_length;
            }
          }
        }
        push @files,
            {
             file_index      => scalar @files,
             path            => $path,
             filename        => $parts->[-1],
             path_components => $components . 'e',
             length          => $length,
             attr            => $entry->{attr},
             pieces_root     => $root,
             sha1            => $entry->{sha1},
             symlink_path    => $entry->{'symlink path'}};
      }
      if ( keys %roots ) { die "Extra v2 files\n"; }
      my $pieces = $info->{pieces};
      if ( $v1 ) {
        my $expected;
        {
          use integer;
          $expected = $stream ? 1 + ( $stream - 1 ) / $piece_length : 0;
        }
        unless (    defined $pieces
                 && !ref $pieces
                 && length( $pieces ) % 20 == 0
                 && length( $pieces ) / 20 == $expected )
        {
          die "Invalid piece count\n";
        }
        $result->{piece_count}        = $expected;
        $result->{pieces_fingerprint} = md5_hex( $pieces );
      } else {
        $result->{piece_count} = $v2_pieces;
      }
      $result->{files}        = \@files;
      $result->{file_count}   = $count;
      $result->{total_length} = $total;
      $result->{piece_length} = $piece_length;
    }
    $result->{ok} = 1;
    1;
  };
  unless ( $success ) {
    my $reason = $@;
    chomp $reason;
    $result = {ok => 0, mode => $mode, problem => $reason, ih => $result->{ih}};
    if ( $options{errors} ) {
      $options{errors}->report(
                                condition => 'torrent_decode_failed',
                                scope     => 'TORRENT',
                                operation => $mode,
                                variant   => $reason,
                                message   => $reason,
                                ih        => $result->{ih} );
    }
  }
  return $result;
}

# Only top-level info marks a span. Skip allocations for its descendants
# in shallow mode while still validating structural boundaries and key order.
sub _dictionary ( $context, $level, $keep ) {
  my %values;
  my $previous;
  until ( /\Ge/gc ) {
    my $key = _string( 1 );
    if ( defined $previous && $key le $previous ) {
      die "Duplicate or unsorted dictionary key\n";
    }
    $previous = $key;
    if ( $level == 1 && $key eq 'info' ) {
      $context->{start} = pos();
      unless ( /\Gd/gc )               { die "Invalid info dictionary\n"; }
      if     ( $context->{limit} < 2 ) { die "Nesting limit exceeded\n"; }
      my $info = _dictionary( $context, 2, $context->{deep} );
      $context->{length} = pos() - $context->{start};
      if ( $context->{deep} ) { $values{info} = $info; }
      next;
    }
    my $identity_field =
        $level == 2 && defined $context->{start} && !defined $context->{length};
    my $version = $identity_field && $key eq 'meta version';
    if ( $identity_field && $key eq 'pieces' ) { $context->{pieces} = 1; }

    # A source string can explain provenance without allocating the manifest.
    my $source = $identity_field && $key eq 'source' && /\G(?=[0-9])/gc;
    my $value  = _value( $context, $level + 1, $keep || $version || $source );
    if ( $source ) { $context->{source} = $value; }
    if ( $version ) {
      unless ( ref $value eq 'SCALAR' && $$value eq '2' ) {
        die "Invalid meta version\n";
      }
      $context->{v2} = 1;
    }
    if ( $keep ) { $values{$key} = $value; }
  }
  return $keep ? \%values : undef;
}

sub _string ( $keep ) {
  unless ( /\G(0|[1-9][0-9]*):/gc ) { die "Invalid byte string\n"; }
  my $length = $1;
  my $start  = pos();
  if ( $length > length() - $start ) { die "Truncated byte string\n"; }
  pos() = $start + $length;
  return $keep ? substr( $_, $start, $length ) : undef;
}

sub _value ( $context, $level, $keep ) {
  if ( /\Gi(0|-?[1-9][0-9]*)e/gc ) {
    unless ( $keep ) { return; }
    my $number = $1;
    return \$number;
  }
  if ( /\G([ld])/gc ) {
    if ( $level > $context->{limit} ) { die "Nesting limit exceeded\n"; }
    if ( $1 eq 'd' ) { return _dictionary( $context, $level, $keep ); }
    my @items;
    until ( /\Ge/gc ) {
      my $value = _value( $context, $level + 1, $keep );
      if ( $keep ) { push @items, $value; }
    }
    return $keep ? \@items : undef;
  }
  return _string( $keep );
}
1;
