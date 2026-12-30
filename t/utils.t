use v5.40;
use common::sense;
use feature qw(signatures);
use Test::More;
use HBClient::Utils qw(human_bytes utc_timestamp);
is human_bytes( 0 ),       '0 B',      'zero bytes';
is human_bytes( 1023 ),    '1023 B',   'under one KiB';
is human_bytes( 1024 ),    '1.00 KiB', 'binary boundary';
is human_bytes( 1536 ),    '1.50 KiB', 'fractional units';
is human_bytes( 1024**4 ), '1.00 TiB', 'drive capacity';
is human_bytes( 1024**3 + 1, minimum => 1 ), '1.01 GiB',
    'minimum rounded upward';
is utc_timestamp( 0 ),          '1970-01-01T00:00:00Z', 'epoch zero';
is utc_timestamp( 1709164800 ), '2024-02-29T00:00:00Z', 'UTC leap day';
eval { human_bytes( -1 ) };
like $@, qr/byte count/, 'negative storage rejected';
eval { utc_timestamp( 'yesterday' ) };
like $@, qr/epoch/, 'invalid epoch rejected';
done_testing;
