use v5.40;
use common::sense;

use Digest::MD5 qw(md5_hex);
use Digest::SHA qw(sha1_hex sha256_hex);
use File::Temp  qw(tempdir);
use Test::More;

use HBClient::Errors;
use HBClient::Torrent::Bencode;

my $decoder = 'HBClient::Torrent::Bencode';
my $pieces  = "\0\xff" x 10;
my $info = "d6:lengthi1e4:name3:12312:piece lengthi1e6:pieces20:$pieces" . 'e';
my $prefix = 'd7:comment6:4:info4:info';
my $bytes  = $prefix . $info . '8:metadata' . 'd4:info1:xee';
for my $mode ( qw(shallow deep) ) {
  my $data = $decoder->decode( $bytes, mode => $mode );
  ok $data->{ok}, $mode;
  is $data->{ih},          sha1_hex( $info ), 'original bytes';
  is $data->{info_offset}, length( $prefix ), 'ignores fake marker';
  is substr( $bytes, $data->{info_offset}, $data->{info_length} ), $info,
      'exact span';
  is $data->{outer}{metadata}{info}, 'x', 'outer dictionary after info';
  for my $bad (
                '',
                'de',
                'd4:infoi1ee',
                $bytes . 'x',
                substr( $bytes, 0, -2 ),
                'd4:infod1:ai01eee',
                'd4:infod1:ai1e1:ai2eee',
                'd4:infod1:b0:1:a0:ee',
                'd4:infod1:a9999:ee',
                'd4:infod1:a' . ( 'l' x 50 ) . ( 'e' x 52 ) )
  {
    ok !$decoder->decode( $bad, mode => $mode )->{ok},
        "$mode rejects malformed input";
  }
}
my $shallow = $decoder->decode( $bytes );
ok !exists $shallow->{info} && !exists $shallow->{files},
    'shallow skips inner structures';
my $deep = $decoder->decode( $bytes, mode => 'deep' );
is $deep->{files}[0]{path_components}, 'l3:123e',
    'numeric filename remains bytes';
is $deep->{pieces_fingerprint}, md5_hex( $pieces ), 'piece fingerprint';
my $files = 'ld6:lengthi0e4:pathl1:a1:beed4:attr1:p6:lengthi1e4:pathl1:peee';
my $multi =
      "d4:infod5:files"
    . $files
    . "4:name1:x12:piece lengthi1e6:pieces20:"
    . $pieces . 'ee';
my $manifest = $decoder->decode( $multi, mode => 'deep' );
is $manifest->{file_count},           1,     'exclude padding from count';
is $manifest->{total_length},         0,     'zero file retained';
is $manifest->{files}[1]{file_index}, 1,     'padding retains index';
is $manifest->{files}[0]{path},       'a/b', 'component order';
my $tree =
    '9:file treed1:xd0:d6:lengthi1e11:pieces root32:' . ( 'r' x 32 ) . 'eee';

for my $hybrid ( 0, 1 ) {
  my $dictionary = 'd'
      . $tree
      . ( $hybrid ? '6:lengthi1e' : '' )
      . '12:meta versioni2e4:name1:x12:piece lengthi16384e'
      . ( $hybrid ? "6:pieces20:$pieces" : '' ) . 'e';
  for my $mode ( qw(shallow deep) ) {
    my $data = $decoder->decode( 'd4:info' . $dictionary . 'e', mode => $mode );
    ok $data->{ok}, "v2 $mode";
    is $data->{ih},
        $hybrid ? sha1_hex( $dictionary ) : sha256_hex( $dictionary ),
        'primary identity';
    is $data->{ih_v2}, $hybrid ? sha256_hex( $dictionary ) : undef,
        'hybrid alias only';
  }
}
for my $bad ( $bytes =~ s/i1e/1:1/r,
              $bytes =~ s/i1e/i2e/r,
              $multi =~ s/1:a/2:../r,
              $multi =~ s/4:name/6:lengthi0e4:name/r )
{
  ok $decoder->decode( $bad )->{ok}, 'shallow accepts structure';
  ok !$decoder->decode( $bad, mode => 'deep' )->{ok},
      'deep rejects invalid manifest';
}
my $root   = tempdir( CLEANUP => 1 );
my $errors = HBClient::Errors->new( root => $root );
ok !$decoder->decode( 'de', errors => $errors )->{ok},
    'nonfatal malformed torrent';
ok -s "$root/logs/errors.log", 'logged through existing handler';
done_testing;
