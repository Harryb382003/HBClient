package HBClient::Source::Local;
use v5.40;
use common::sense;

use Errno   ();
use Fcntl   qw(O_RDONLY O_NOFOLLOW O_NONBLOCK);
use feature qw(signatures);
use File::Spec;
use Time::HiRes ();

sub new ( $class, %options ) {
  my $errors      = delete $options{errors};
  my $directories = delete $options{excluded_directories};
  if     ( keys %options ) { die "Unknown local discovery option\n"; }
  unless ( ref $directories eq 'ARRAY' ) {
    die "Expected an explicit exclusion list\n";
  }
  for my $directory ( @$directories ) {
    unless (    defined $directory
             && !ref $directory
             && File::Spec->file_name_is_absolute( $directory )
             && index( $directory, "\0" ) < 0 )
    {
      die "Expected absolute exclusion paths\n";
    }
  }
  return bless {excluded => [@$directories], errors => $errors}, $class;
}

# The discovery stat is a precondition, not a guarantee that the pathname
# still denotes the same object. Check both the handle and the path.
sub acquire ( $class, $path, $expected ) {
  sysopen( my $handle, $path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK )
      or die "Open failed: $!\n";
  binmode $handle;
  my $bytes = '';
  for my $stage ( qw(before after pathname) ) {
    my @stat =
        $stage eq 'pathname'
        ? Time::HiRes::lstat( $path )
        : Time::HiRes::stat( $handle );
    unless (    @stat
             && ( $stat[2] & 0170000 ) == 0100000
             && $stat[0] == $expected->{device}
             && $stat[1] == $expected->{inode}
             && $stat[7] == $expected->{size}
             && sprintf( '%.0f', $stat[9] * 1_000_000 ) eq $expected->{mtime}
             && sprintf( '%.0f', $stat[10] * 1_000_000 ) eq $expected->{ctime} )
    {
      die "File changed during acquisition\n";
    }
    if ( $stage eq 'before' ) {
      while ( length( $bytes ) < $expected->{size} ) {
        my $count = sysread( $handle, $bytes, 131072, length $bytes );
        unless ( defined $count ) { die "Read failed: $!\n"; }
        unless ( $count )         { die "Short read\n"; }
      }
      if ( length( $bytes ) != $expected->{size} ) {
        die "File grew during read\n";
      }
    }
  }
  close $handle or die "Close failed: $!\n";
  return $bytes;
}

sub discover ( $self, $roots, $resolver ) {
  unless ( $resolver ) { die "Volume policy required for discovery\n"; }
  unless ( ref $roots eq 'ARRAY' && @$roots ) { die "Expected search roots\n"; }
  my ( %excluded, %identity, %pruned, %visited, %files, %volumes, @failures );

  # Compare directory identities too, for alternate spellings on macOS.
  for my $directory ( @{$self->{excluded}} ) {
    my $path = File::Spec->canonpath( $directory );
    utf8::encode( $path ) if utf8::is_utf8( $path );
    $excluded{$path} = $directory;
    my @info = stat $path;
    if ( @info ) { $identity{"$info[0]:$info[1]"} = $directory; }
  }
  my $failure = sub ( $operation, $path ) {
    my $entry = {
                 operation => $operation,
                 path      => $path,
                 errno     => 0 + $!,
                 message   => "$!"};
    push @failures, $entry;
    if ( $self->{errors} ) {
      $self->{errors}->report(
                               condition => 'filesystem_failed',
                               scope     => 'FILE',
                               %$entry );
    }
  };
ROOT: for my $root ( @$roots ) {
    unless ( defined $root && length $root && !ref $root && $root !~ /\0/ ) {
      die "Invalid discovery root\n";
    }
    my $absolute = File::Spec->rel2abs( $root );
    utf8::encode( $absolute ) if utf8::is_utf8( $absolute );
    if ( $absolute =~ m{(?:^|/)\.\.(?:/|$)} ) {
      die "Resolve parent components before discovery\n";
    }

    # Explicit file inputs must pass the same gates as a walk from above.
    my $path = '';
    my @info;
    for my $part ( '', grep {length} split m{/}, $absolute ) {
      $path = $path eq '/' ? "/$part" : "$path/$part";
      if ( exists $excluded{$path} ) { $pruned{$excluded{$path}}++; next ROOT; }
      @info = lstat $path;
      unless ( @info ) { $failure->( 'lstat', $path ); next ROOT; }
      if     ( -l _ )  { next ROOT; }
      my $blocked = $identity{"$info[0]:$info[1]"};
      if ( defined $blocked ) { $pruned{$blocked}++; next ROOT; }
    }
    my $device = $info[0];
    my $volume;
    if ( $resolver ) {
      $volume = eval { $resolver->resolve( $absolute, $device ) };
      if ( $volume ) { $volumes{$volume->{mount}} = $volume->{volume_uuid}; }
      else {
        unless ( $@ ) { next ROOT; }
        my $entry = {
                     operation => 'resolve volume',
                     path      => $absolute,
                     message   => "$@"};
        push @failures, $entry;
        if ( $self->{errors} ) {
          $self->{errors}->report(
                                   condition => 'volume_probe_failed',
                                   scope     => 'FILE',
                                   %$entry );
        }
        next ROOT;
      }
    }
    my @pending = ( [ $path, \@info ] );
    while ( @pending ) {
      my ( $candidate, $attributes ) = @{pop @pending};
      my ( $dev, $inode, $mode ) = @$attributes[ 0, 1, 2 ];
      if ( ( $mode & 0170000 ) == 0100000 ) {
        if ( $candidate =~ /\.torrent\z/i ) {

 # Recheck only candidates at high resolution. Preserve the inode as an integer.
          my @precise = Time::HiRes::lstat( $candidate );
          unless ( @precise ) { $failure->( 'lstat', $candidate ); next; }
          unless (    $precise[0] == $dev
                   && $precise[1] == $inode
                   && ( $precise[2] & 0170000 ) == 0100000 )
          {
            local $! = Errno::ESTALE();
            $failure->( 'changed during discovery', $candidate );
            next;
          }
          $files{$candidate} = {
                        device => $dev,
                        inode  => $inode,
                        size   => $precise[7],
                        mtime => 0 + sprintf( '%.0f', $precise[9] * 1_000_000 ),
                        ctime => 0 + sprintf( '%.0f', $precise[10] * 1_000_000 )
          };
          if ( $volume ) {
            $files{$candidate}{permission}  = $volume->{permission};
            $files{$candidate}{volume_uuid} = $volume->{volume_uuid};
            $files{$candidate}{path} =
                substr( $candidate, length $volume->{prefix} );
          }
        }
        next;
      }
      unless ( ( $mode & 0170000 ) == 0040000 ) { next; }
      my $key = "$dev:$inode";
      if ( $visited{$key}++ ) { next; }
      my $handle;
      unless ( opendir( $handle, $candidate ) ) {
        $failure->( 'opendir', $candidate );
        next;
      }

    # Prune before queueing children. Each mounted filesystem gets its own root.
      while ( 1 ) {
        $! = 0;
        my $name = readdir $handle;
        unless ( defined $name ) {
          if ( $! ) { $failure->( 'readdir', $candidate ); }
          last;
        }
        if ( $name eq '.' || $name eq '..' ) { next; }
        my $child = $candidate eq '/' ? "/$name" : "$candidate/$name";
        if ( exists $excluded{$child} ) { $pruned{$excluded{$child}}++; next; }
        my @child = lstat $child;
        unless ( @child ) { $failure->( 'lstat', $child ); next; }
        if     ( $child[0] != $device || -l _ ) { next; }
        if     ( -d _ ) {
          my $blocked = $identity{"$child[0]:$child[1]"};
          if ( defined $blocked ) { $pruned{$blocked}++; next; }
        } elsif ( $name !~ /\.torrent\z/i ) {
          next;
        }
        push @pending, [ $child, \@child ];
      }
      closedir $handle;
    }
  }
  return {
          volumes     => \%volumes,
          files       => \%files,
          pruned      => \%pruned,
          failures    => \@failures,
          directories => scalar keys %visited};
}
1;
