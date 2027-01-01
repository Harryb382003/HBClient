package HBClient::Source::Local;
use v5.40;
use common::sense;

use feature qw(signatures);
use File::Spec;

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

sub discover ( $self, $roots ) {
  unless ( ref $roots eq 'ARRAY' && @$roots ) { die "Expected search roots\n"; }
  my ( %excluded, %identity, %pruned, %visited, %files, @failures );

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
    my $device  = $info[0];
    my @pending = ( [ $path, \@info ] );
    while ( @pending ) {
      my ( $candidate, $attributes ) = @{pop @pending};
      my ( $dev, $inode, $mode, $size, $mtime, $ctime ) =
          @$attributes[ 0, 1, 2, 7, 9, 10 ];
      if ( ( $mode & 0170000 ) == 0100000 ) {
        if ( $candidate =~ /\.torrent\z/i ) {
          $files{$candidate} = {
                                device => $dev,
                                inode  => $inode,
                                size   => $size,
                                mtime  => $mtime,
                                ctime  => $ctime};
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
          files       => \%files,
          pruned      => \%pruned,
          failures    => \@failures,
          directories => scalar keys %visited};
}
1;
