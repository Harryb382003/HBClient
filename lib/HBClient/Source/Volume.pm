package HBClient::Source::Volume;
use v5.40;
use common::sense;

use feature     qw(signatures);
use XML::LibXML ();

# One resolver per scan. Device names and mount points can change on remount.
sub new ( $class, %options ) {
  return
      bless {
             snapshot => $options{snapshot},
             probe    => $options{probe},
             devices  => {}
      }, $class;
}

# The snapshot deliberately contains no file listings. APFS roles must be
# checked before UUID conflicts because system partitions may share IDs.
sub inventory ( $self ) {
  my @rows;
  my $disks = _plist( 'list', '-plist' );
  my $apfs  = _plist( 'apfs', 'list', '-plist' );
  my %roles;
  for my $volume (
         $apfs->findnodes( '//key[.="Volumes"]/following-sibling::*[1]/dict' ) )
  {
    my $id = $volume->findvalue(
                        './key[.="DeviceIdentifier"]/following-sibling::*[1]' );
    my @roles = map { $_->textContent }
        $volume->findnodes( './key[.="Roles"]/following-sibling::*[1]/string' );
    $roles{$id} = \@roles;
  }
  my @devices = $disks->findnodes(
    '/plist/dict/key[.="AllDisksAndPartitions"]/following-sibling::*[1]/dict' );
  unless ( @devices ) { die "Missing disk inventory\n"; }
  for my $disk ( @devices ) {
    my @children = $disk->findnodes(
      './key[.="Partitions" or .="APFSVolumes"]/following-sibling::*[1]/dict' );
    unless ( @children ) { @children = ( $disk ); }
    for my $item ( @children ) {
      my $id = $item->findvalue(
                        './key[.="DeviceIdentifier"]/following-sibling::*[1]' );
      my $type =
          $item->findvalue( './key[.="Content"]/following-sibling::*[1]' );
      if ( $id =~ /^disk[0-9]+s[0-9]+s[0-9]+$/ ) { next; }
      if ( $type =~
/^(?:EFI|Apple_APFS.*|Apple_Boot|Apple_partition_map|.*partition_scheme)$/
        && !exists $roles{$id} )
      {
        next;
      }
      unless ( $id =~ /\Adisk\d+(?:s\d+)*\z/ ) {
        die "Invalid disk identifier\n";
      }
      if ( $item->parentNode->findvalue( 'preceding-sibling::key[1]' ) eq
           'APFSVolumes' )
      {
        unless ( exists $roles{$id} ) { die "Missing APFS roles for $id\n"; }
      }
      my $roles = $roles{$id} // [];
      if ( grep { $_ ne 'Data' } @$roles ) {
        next;
      }
      my $info = _plist( 'info', '-plist', $id );
      my %data;
      for my $key ( $info->findnodes( '/plist/dict/key' ) ) {
        my ( $value ) = $key->findnodes( 'following-sibling::*[1]' );
        my $tag = $value->nodeName;
        $data{$key->textContent} =
            $tag eq 'true' ? 1 : $tag eq 'false' ? 0 : $value->textContent;
      }
      unless ( ( $data{DeviceIdentifier} // '' ) eq $id ) {
        die "Device changed during enumeration\n";
      }
      my $mount = $data{MountPoint} || undef;
      if ( defined $mount
           && ( $mount eq '/' || $mount =~ m{^/System/Volumes/(?!Data\z)} ) )
      {
        next;
      }
      if ( ( $data{FilesystemType} // '' ) eq 'apfs' && !exists $roles{$id} ) {
        die "Unclassified APFS volume $id\n";
      }
      if (    $data{APFSSnapshot}
           || $data{TimeMachineBackup}
           || ( $mount // '' ) =~ m{^/Volumes/\.timemachine/} )
      {
        next;
      }
      if ( defined $mount ) { utf8::encode( $mount ); }
      push @rows,
          {
           volume_uuid => $data{VolumeUUID},
           name        => $data{VolumeName} || $data{VolumeUUID} || $id,
           mount_point => $mount,
           filesystem  => $data{FilesystemType},
           capacity    => $data{TotalSize},
           internal    => $data{Internal},
           removable   => $data{Removable},
           ejectable   => $data{Ejectable},
           writable    => (
                $data{WritableVolume} && $data{WritableMedia} && $data{Writable}
           ) ? 1 : 0};
    }
  }
  return \@rows;
}

# Only a complete inventory establishes absence. Keep historical mount points
# in SQL, never use them to authorize a current filesystem operation.
sub plan ( $self, $config, $known = [] ) {
  my $permissions = $config->get( 'volumes' );
  my $unknown     = $config->get( 'unknown_volume' );
  my %registry =
      map { uc( $_->{volume_uuid} ) => {%$_, availability => 'UNKNOWN'} }
      @$known;
  for my $uuid ( keys %registry ) {
    $registry{$uuid}{permission} = $permissions->{$uuid} // $unknown;
  }
  my $snapshot = $self->{snapshot};
  my $rows     = eval { defined $snapshot ? $snapshot->() : $self->inventory };
  my $failure  = $@;
  my @issues;
  my @observations;
  $self->{devices} = {};
  my $plan = {
              registry     => \%registry,
              issues       => \@issues,
              observations => \@observations};
  $self->{plan} = $plan;

  unless ( ref $rows eq 'ARRAY' ) {
    push @issues,
        {
         condition => 'volume_probe_failed',
         message   => $failure || 'Incomplete inventory'};
    return $plan;
  }
  my %counts;
  for my $row ( @$rows ) {
    my $uuid = uc( $row->{volume_uuid} // '' );
    unless (    $uuid =~ /\A[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}\z/
             && $uuid =~ /[1-9A-F]/ )
    {
      push @issues,
          {
           condition => 'volume_uuid_missing',
           message   => "Invalid UUID for $row->{name}"};
      next;
    }
    ++$counts{$uuid};
  }
  unless ( @issues ) {
    for my $entry ( values %registry ) { $entry->{availability} = 'OFFLINE'; }
  }
  my $now = time;
  for my $row ( @$rows ) {
    my $uuid = uc( $row->{volume_uuid} // '' );
    unless ( $counts{$uuid} ) { next; }
    if     ( $counts{$uuid} > 1 ) {
      push @issues,
          {
           condition => 'volume_uuid_conflict',
           message   => "Conflicting UUID $uuid"};
      delete $counts{$uuid};
      if ( $registry{$uuid} ) { $registry{$uuid}{availability} = 'UNKNOWN'; }
      next;
    }
    my $mode = $permissions->{$uuid} // $unknown;
    if ( $mode eq 'include' && !$row->{writable} && $row->{mount_point} ) {
      $mode = 'readonly';
    }
    my $entry = {
                 %$row,
                 volume_uuid  => $uuid,
                 availability => $row->{mount_point} ? 'MOUNTED' : 'UNMOUNTED',
                 permission   => $mode};
    $registry{$uuid} = $entry;
    my %record = map { $_ => $entry->{$_} }
        qw(volume_uuid name filesystem capacity internal removable ejectable);
    if ( $entry->{mount_point} ) {
      $record{mount_point} = $entry->{mount_point};
    }
    $record{last_seen} = $now;
    push @observations, \%record;
  }
  return $plan;
}

# Before a future filesystem mutation, recheck the destination or source
# against a fresh snapshot. An old inventory cannot authorize a write.
sub require_write ( $self, $config, $path, $expected_uuid ) {
  my $fresh = ref( $self )
      ->new( snapshot => $self->{snapshot}, probe => $self->{probe} );
  $fresh->plan( $config );
  my @attributes = lstat $path;
  unless ( @attributes && !-l _ ) { die "volume_changed_during_operation\n"; }
  my $live = $fresh->resolve( $path, $attributes[0] );
  unless ( $live && $live->{volume_uuid} eq uc( $expected_uuid ) ) {
    die "volume_changed_during_operation\n";
  }
  unless ( $live->{permission} eq 'include' ) {
    die "volume_readonly_violation\n";
  }
  return 1;
}

sub resolve ( $self, $root, $device ) {
  my ( $disk, $mount );
  if ( $self->{probe} ) {
    ( $disk, $mount ) = $self->{probe}->( 'mount', $root );
  } else {
    local $ENV{LC_ALL} = 'C';
    open my $df, '-|', '/bin/df', '-P', $root or die "Cannot start df: $!\n";
    my $header = <$df>;
    my $line   = <$df>;
    unless ( close $df && defined $line ) { die "Mount lookup failed\n"; }
    ( $disk, $mount ) = $line =~
m{\A(/dev/disk[0-9]+(?:s[0-9]+)*)\s+\d+\s+\d+\s+-?\d+\s+\d+%\s+(/[^\n]*)\n?\z};
  }
  unless ( defined $disk && defined $mount && $mount =~ m{^/} ) {
    die "Unsupported mount or missing disk identity\n";
  }
  my $base = $mount;

  # macOS exposes the writable Data volume through firmlinks such as /Users.
  if (    $mount eq '/System/Volumes/Data'
       && $root ne $mount
       && index( $root, "$mount/" ) != 0 )
  {
    my @alias  = stat "$mount$root";
    my @actual = stat $root;
    unless (    @alias
             && @actual
             && $alias[0] == $device
             && $alias[1] == $actual[1] )
    {
      die "Cannot verify Data volume alias\n";
    }
    $base = '/';
  }
  unless ( $base eq '/' || $root eq $base || index( $root, "$base/" ) == 0 ) {
    die "Root outside reported mount\n";
  }
  my @mounted = stat $mount;
  unless ( @mounted && $mounted[0] == $device ) {
    die "Volume changed during discovery\n";
  }
  unless ( exists $self->{devices}{$disk} ) {
    my $uuid;
    if ( $self->{probe} ) {
      $uuid = $self->{probe}->( 'uuid', $disk );
    } else {
      open my $info, '-|', '/usr/sbin/diskutil', 'info', '-plist', $disk
          or die "Cannot start diskutil: $!\n";
      local $/;
      my $plist = <$info>;
      unless ( close $info && defined $plist ) {
        die "Volume UUID lookup failed\n";
      }
      ( $uuid ) = $plist =~ m{<key>VolumeUUID</key>\s*<string>([^<]+)</string>};
    }
    unless (    defined $uuid
             && $uuid =~ /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i
             && $uuid =~ /[1-9a-f]/i )
    {
      die "Missing or invalid volume UUID\n";
    }
    $self->{devices}{$disk} = $uuid;
  }
  my $uuid  = uc $self->{devices}{$disk};
  my $entry = $self->{plan}{registry}{$uuid};
  unless ( $entry ) { return undef; }
  unless (    $entry->{availability} eq 'MOUNTED'
           && $entry->{mount_point} eq $mount )
  {
    die "Volume not approved or changed during discovery\n";
  }
  unless (    $entry->{permission} eq 'include'
           || $entry->{permission} eq 'readonly' )
  {
    return undef;
  }
  return {
          permission  => $entry->{permission},
          volume_uuid => $uuid,
          mount       => $mount,
          prefix      => $base eq '/' ? '/' : "$base/"};
}

sub _plist ( @arguments ) {
  open my $pipe, '-|', '/usr/sbin/diskutil', @arguments
      or die "Cannot run diskutil: $!\n";
  local $/;
  my $xml = <$pipe>;
  unless ( close $pipe && defined $xml ) { die "diskutil @arguments failed\n"; }
  my $doc = XML::LibXML->load_xml(
                                   string          => $xml,
                                   no_network      => 1,
                                   load_ext_dtd    => 0,
                                   expand_entities => 0 );
  unless ( $doc->exists( '/plist/dict' ) ) {
    die "Invalid diskutil response\n";
  }
  return $doc;
}
1;
