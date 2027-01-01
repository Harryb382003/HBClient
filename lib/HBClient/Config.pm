package HBClient::Config;
use v5.40;
use common::sense;

use Errno   qw(ENOENT);
use Fcntl   qw(O_RDONLY O_NONBLOCK);
use feature qw(signatures);
use File::Spec;

use HBClient::Utils qw(duration_seconds);

# Names are unique across sections so runtime overrides stay flat.
# Each definition supplies the section, default and accepted value type.
my %settings = (
   unknown_volume         => [ 'discovery',         'ask', 'policy' ],
   volumes                => [ 'volumes',           {},    'permissions' ],
   excluded_directories   => [ 'exclude',           [],    'directory list' ],
   installed_clients      => [ 'installed clients', [],    'client list' ],
   maximum_batch_datasets => [ 'injector',          100,   'positive integer' ],
   maximum_batch_operations => [ 'injector', 10000, 'positive integer' ],
   sql_batch_size           => [ 'database', 100,   'positive integer' ],
   backup_qty               => [ 'backup',   3,     'positive integer' ],
   backup_interval          => [ 'backup',   '24h', 'duration' ],
   backup_operations        => [ 'backup',   10000, 'nonnegative integer' ],
   backup_on_startup        => [ 'backup',   1,     'boolean' ],
   backup_after_import      => [ 'backup',   1,     'boolean' ],
   backup_after_recovery    => [ 'backup',   1,     'boolean' ],
   backup_retry_interval    => [ 'backup',   '15m', 'positive duration' ],
   early_rotation           => [ 'backup',   1,     'boolean' ],
   minimum_retained         => [ 'backup',   2,     'integer >= 2' ],
   space_multiplier         => [ 'backup',   1.5,   'number >= 1' ],
   reserve_percent          => [ 'storage',  2,     'percentage below 100' ], );
my %sections = map { $_->[0] => 1 } values %settings;

sub new ( $class, %options ) {

  # Database placement never selects the user configuration.
  delete $options{root};
  my $explicit = exists $options{config_path};
  my $path     = delete $options{config_path};
  if (
       $explicit
       && (   !defined $path
            || ref $path
            || !length $path
            || index( $path, "\0" ) >= 0 ) )
  {
    die "Invalid configuration path\n";
  }
  unless ( $explicit ) {
    my $home = $ENV{HOME};
    if ( defined $home && File::Spec->file_name_is_absolute( $home ) ) {
      $path = File::Spec->catfile( $home, '.hbclientrc' );
    }
  }
  my %values;
  for my $name ( keys %settings ) {
    $values{$name} = _value( $name, $settings{$name}[1], 'Default' );
  }

  # Only the absence of an implicit profile file permits silent defaults.
  # Parse every configured value even if a later override will supersede it.
  if ( defined $path && ( lstat( $path ) || $explicit || !$!{ENOENT} ) ) {
    my $file;
    unless ( sysopen( $file, $path, O_RDONLY | O_NONBLOCK ) && -f $file ) {
      die "Cannot read configuration file $path (expected a regular file)\n";
    }
    my $section = '';
    my %seen;
    my $line_number = 0;
    local $/ = "\n";
    while ( 1 ) {
      local $! = 0;
      my $line = <$file>;
      unless ( defined $line ) {
        if ( $! ) {
          die "Cannot finish reading configuration file $path: $!\n";
        }
        last;
      }
      ++$line_number;
      my $location = "$path line $line_number.";
      $line =~ s/^\s+|\s+$//g;
      if ( !length $line || $line =~ /^[#;]/ ) { next; }

      # Paths can contain spaces and literal comment characters.
      if ( $line =~ /\A\[([a-zA-Z0-9_ ]+)\](?:\s+[#;].*)?\z/ ) {
        $section = $1;
        unless ( $sections{$section} ) {
          die "$location Unknown section [$section]\n";
        }
        next;
      }
      if ( $section eq 'exclude' || $section eq 'installed clients' ) {
        unless ( utf8::decode( $line ) ) { die "$location Invalid UTF-8\n"; }
        my $name =
            $section eq 'exclude'
            ? 'excluded_directories'
            : 'installed_clients';
        my $entries = _value( $name, [$line], $location );
        push @{$values{$name}}, @$entries;
        next;
      }
      $line =~ s/\s+[#;].*$//;
      unless ( $line =~ /\A([a-zA-Z0-9_]+)\s*=\s*(.*)\z/ ) {
        die "$location Expected [section] or setting = value\n";
      }
      my ( $name, $input ) = ( $1, $2 );
      if ( $section eq 'volumes' ) {
        my $entry = _value( 'volumes', {$input => $name}, $location );
        my ( $uuid ) = keys %$entry;
        if ( exists $values{volumes}{$uuid}
             && $values{volumes}{$uuid} ne $name )
        {
          die "$location volume_permission_conflict for $uuid\n";
        }
        $values{volumes}{$uuid} = $name;
        next;
      }
      unless ( exists $settings{$name} ) {
        die "$location Unknown setting $name\n";
      }
      my $expected = $settings{$name}[0];
      unless ( $section eq $expected ) {
        die "$location $name belongs in [$expected]\n";
      }
      if ( $seen{$name}++ ) { die "$location Duplicate setting $name\n"; }
      $values{$name} = _value( $name, $input, $location );
    }
    close $file or die "Cannot close configuration file $path: $!\n";
  }
  for my $name ( sort keys %options ) {
    unless ( exists $settings{$name} ) {
      die "Unknown runtime setting $name\n";
    }
    $values{$name} = _value( $name, $options{$name}, 'Runtime override.' );
  }
  return bless \%values, $class;
}

sub get ( $self, $name ) {
  unless ( exists $settings{$name} )       { die "Unknown setting $name\n"; }
  if     ( ref $self->{$name} eq 'ARRAY' ) { return [ @{$self->{$name}} ]; }
  if     ( ref $self->{$name} eq 'HASH' )  { return {%{$self->{$name}}}; }
  return $self->{$name};
}

sub _value ( $name, $input, $location ) {
  my ( $section, undef, $type ) = $settings{$name}->@*;
  if ( $type eq 'policy' ) {
    unless (    defined $input
             && !ref $input
             && $input =~ /\A(?:ask|include|exclude|readonly)\z/ )
    {
      die "$location Invalid unknown_volume\n";
    }
    return $input;
  }
  if ( $type eq 'permissions' ) {
    unless ( ref $input eq 'HASH' ) {
      die "$location Expected UUID permissions\n";
    }
    my %permissions;
    for my $key ( keys %$input ) {
      my $uuid = uc $key;
      my $mode = $input->{$key};
      unless (    $uuid =~ /\A[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}\z/
               && $uuid =~ /[1-9A-F]/
               && defined $mode
               && $mode =~ /\A(?:include|exclude|readonly)\z/ )
      {
        die "$location Invalid volume permission\n";
      }
      if ( exists $permissions{$uuid} && $permissions{$uuid} ne $mode ) {
        die "$location volume_permission_conflict\n";
      }
      $permissions{$uuid} = $mode;
    }
    return \%permissions;
  }
  if ( $type eq 'directory list' || $type eq 'client list' ) {
    unless ( ref $input eq 'ARRAY' ) {
      die "$location Expected a list for $name\n";
    }
    my @entries;
    for my $entry ( @$input ) {
      unless (    defined $entry
               && !ref $entry
               && length $entry
               && $entry !~ /[\0\r\n]/ )
      {
        die "$location Invalid entry for $name\n";
      }
      my $value = $entry;
      if ( $type eq 'client list' ) {
        unless ( $value =~ /\A[a-zA-Z][a-zA-Z0-9_-]*\z/ ) {
          die "$location Invalid client name in [$section]\n";
        }
      } else {
        if ( $value =~ m{\A~/} ) {
          my $home = $ENV{HOME};
          unless (    defined $home
                   && File::Spec->file_name_is_absolute( $home )
                   && utf8::decode( $home ) )
          {
            die "$location Cannot resolve home directory\n";
          }
          $value =~ s{\A~}{$home};
        }
        unless ( File::Spec->file_name_is_absolute( $value )
                 && $value !~ m{(?:^|/)\.\.(?:/|$)} )
        {
          die "$location Expected absolute or ~/ paths for $name\n";
        }
      }
      push @entries, $value;
    }
    return \@entries;
  }
  my $value = defined $input && !ref $input ? "$input" : '';
  my $integer =
      $value =~ /\A(?:0|[1-9][0-9]*)\z/ && $value <= 9223372036854775807;
  my $decimal =
      $value =~ /\A[0-9]+(?:[.][0-9]+)?\z/ && $value <= 9223372036854775807;
  if ( $type eq 'duration' || $type eq 'positive duration' ) {
    my $seconds = eval { duration_seconds( $value ) };
    if ( defined $seconds && ( $seconds > 0 || $type eq 'duration' ) ) {
      return $seconds;
    }
  } elsif (    ( $type eq 'boolean' && $value =~ /\A[01]\z/ )
            || ( $type eq 'positive integer'     && $integer && $value > 0 )
            || ( $type eq 'nonnegative integer'  && $integer )
            || ( $type eq 'integer >= 2'         && $integer && $value >= 2 )
            || ( $type eq 'number >= 1'          && $decimal && $value >= 1 )
            || ( $type eq 'percentage below 100' && $decimal && $value < 100 ) )
  {
    return 0 + $value;
  }
  die "$location Invalid $section settings. $name='$value' expected $type\n";
}
1;
