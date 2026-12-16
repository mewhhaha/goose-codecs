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
