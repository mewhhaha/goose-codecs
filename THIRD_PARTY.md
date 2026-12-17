# Third-party source

## SorinS/goose-compress

[Revision a7038c0](https://github.com/SorinS/goose-compress/tree/a7038c0280e9d3e05b24f535811ea02312fae7d6)
is distributed under [Apache-2.0](licenses/goose-compress-APACHE-2.0).
The upstream tree at this revision has no NOTICE file. Retain the license
and change notices when redistributing the adapted source.

* `src/codecs/deflate.goose` is the upstream DEFLATE writer with local
  namespace, imports and comment updates.
* `src/codecs/support.goose` contains the required extracts of
  `compress.goose` and `flate.goose`, grouped under the same namespace.
* `src/codecs/stream.goose` provides the shared framing and stream lifecycle.
  The original gzip and zlib readers and optional fields are omitted.

The pinned source compiled and encoded a sync-flushed gzip member under
goosew v2026.6-2 direct Wasm and wtime-aot v0.14.0 before extraction.
The independent tests exercise the extracted code.

## Pen

[Revision 0769b24](https://github.com/mewhhaha/pen/tree/0769b2421d0edd7bcc9ddb605de59efc80295119/pen-goose/src)
is distributed under [MIT](licenses/pen-MIT). Retain that notice.

`src/codecs/br_block.goose` combines the LZ77 match finder and bit helpers
from `deflate.goose` with the prefix trees and run encoder from
`brotli.goose`. The adaptation uses a local namespace and non-final 64 KiB
or smaller blocks. It adds a bounded history ring with relative hash links
and supports all RFC 7932 copy length codes. `src/codecs/brotli.goose` supplies stream framing, stored
blocks, buffering, sync points and finalization.

## kaitk/goose-compress

[Revision 2721776](https://github.com/kaitk/goose-compress/tree/2721776a3d717b4901a7a671889af63e96ec7479)
is available under MIT or Apache-2.0. This adaptation uses the
[MIT license](licenses/kaitk-goose-compress-MIT). Retain that notice.

`src/codecs/zs` contains the Zstandard encoder, FSE, literals and Huffman
modules under a local namespace. The support module extracts bit, endian
and XXH64 functions. Integer squaring replaces the math library logarithm
in the FSE cost estimate to remove the gs_log2 native import. The adapter
in `src/codecs/zstd.goose` owns configuration and stream lifecycle.

The decoder adapts the incremental RFC 1951 reader from the same
SorinS/goose-compress revision under Apache-2.0. `src/codecs/inflate.goose`
shares the existing tables, enforces the advertised zlib window and omits
dictionary, reset and whole-buffer interfaces. `src/codecs/decode.goose`
implements the bounded protocol, gzip and zlib framing independently.

## RFC 7932 decoder data

The decoder uses Google's [Brotli v1.2.0](https://github.com/google/brotli/tree/028fb5a23661f123017c060daa546b55cf4bde29)
static dictionary, context, transform and prefix tables under the
[MIT license](licenses/google-brotli-MIT). The Goose reader implements the
RFC and uses the standard format constants. Run
`python3 tests/br_tables.py /path/to/brotli` to verify the two checked-in
data blobs against that Git object. Add `--write` to regenerate them from
c/common/dictionary.bin, context.c and transform.c/h. No foreign decoder code
or compiler is needed to use the blobs. Inter is downloaded by the test
only and is not redistributed.

## Zstandard decoder

The RFC 8878 decoder uses the existing encoder's standard code tables and
XXH64 implementation. The entropy decoding algorithms were developed with
reference to [Go internal/zstd](https://github.com/golang/go/tree/6e676ab2b809d46623acb5988248d95d1eb7939c/src/internal/zstd),
especially fse.go and huff.go. See [Go's BSD license](licenses/go-zstd-BSD).
The Goose implementation uses bounded independent block buffers, explicit
bit positions and resumable frame state. No Go compiler or runtime is used.
