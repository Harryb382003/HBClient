package HBClient::DEV::Diagnostics;
use v5.40;
use common::sense;

use Cwd            qw( abs_path );
use feature        qw( signatures );
use File::Basename qw( dirname );
use POSIX          ();

my $repo = abs_path( dirname( __FILE__ ) . '/../../../..' );
my $revision;

sub environment () {
  return {%{_revision()}};
}

sub _git ( @args ) {
  local $?;
  local $!;
  local $ENV{GIT_OPTIONAL_LOCKS} = 0;
  my $pid = open my $fh, '-|';
  return undef unless defined $pid;
  if ( !$pid ) {
    open STDERR, '>', '/dev/null' or POSIX::_exit( 1 );
    exec '/usr/bin/git', '-C', $repo, '-c', 'core.fsmonitor=false', @args
        or POSIX::_exit( 1 );
  }
  local $/;
  my $output = <$fh> // '';
  return undef unless close $fh;
  return $output;
}

sub _revision () {
  if ( !defined $revision ) {
    $revision = {};
    if ( defined $repo && -e "$repo/.git" && -x '/usr/bin/git' ) {
      my $id = _git( 'rev-parse', '--verify', 'HEAD' );
      if ( defined $id && $id =~ /\A([0-9a-f]{40,64})\s*\z/ ) {
        $revision->{commit} = $1;
        my $status =
            _git( 'status', '--porcelain', '--untracked-files=normal' );
        if ( defined $status ) {
          $revision->{working_tree} = length $status ? 'modified' : 'clean';
        }
      }
    }
  }
  return $revision;
}
1;
