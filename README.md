# goose-codecs

This library lets Goose programs compress and decode streams without
linking a C codec. It supports gzip, raw DEFLATE, zlib, Brotli and
Zstandard. The goal is to replace native compression in consumers such
as DD's HTTP responses and Pen's web exporter while preserving flush
boundaries, format interoperability and explicit decode limits.

The required path is **goosew → direct memory64 Wasm → wtime-aot →
Linux x86-64 ELF**. The DD adapter and Pen exporter component are staged
tests. Consumer defaults are unchanged. See the [format contract](SPEC.md)
and [readiness matrix](READINESS.md) for window limits, unsupported inputs
and open release checks.

## Benchmarks

### C70 · Codec speed work against 17 December

**In release builds every decoder is at least 2.5 times faster than the
previous revision, C69**, and encoders are at least 2.2 times faster, except
gzip on incompressible bytes. Two costs remain, and one is fixed:

* **Brotli and Zstandard output is larger on real text.** The 109,657-byte
  DD script grew 22.9% with Brotli and 12.2% with Zstandard.
* **Release gzip encoding of random bytes** is flat to 16% slower.
* **Fixed: fast (`-O0`) gzip** had become up to 3 times slower because of
  the checksum loop. `-O0` builds now use the sliced checksum again, and
  gzip there matches or beats C69 except on random bytes in fresh processes.

Median time for a 256 KiB stream with eight flushes in a warm process,
release build, as **stock C / C69 / current** in milliseconds:

| Codec | JSON lines | Runs | Text | Random | B12-like |
|---|---:|---:|---:|---:|---:|
| gzip encode | 0.524 / 1.204 / 0.418 | 0.435 / 0.974 / 0.324 | 0.426 / 0.976 / 0.300 | 5.569 / 5.180 / 6.007 | 0.818 / 1.483 / 0.636 |
| gzip decode | 0.173 / 0.554 / 0.172 | 0.096 / 0.337 / 0.072 | 0.090 / 0.327 / 0.071 | 0.074 / 0.277 / 0.036 | 0.167 / 0.623 / 0.171 |
| Brotli encode | 0.815 / 2.369 / 0.530 | 0.348 / 1.711 / 0.089 | 0.145 / 1.563 / 0.089 | 0.383 / 12.869 / 0.057 | 0.648 / 2.136 / 0.128 |
| Brotli decode | 0.098 / 3.247 / 0.233 | 0.194 / 2.478 / 0.041 | 0.197 / 2.634 / 0.048 | 0.014 / 3.849 / 0.017 | 0.271 / 3.564 / 0.109 |
| Zstandard encode | 0.191 / 2.054 / 0.470 | 0.068 / 1.488 / 0.114 | 0.068 / 1.476 / 0.112 | 0.195 / 1.773 / 0.110 | 0.095 / 1.804 / 0.221 |
| Zstandard decode | 0.093 / 1.234 / 0.279 | 0.058 / 0.747 / 0.055 | 0.150 / 0.824 / 0.060 | 0.050 / 0.581 / 0.049 | 0.053 / 0.768 / 0.069 |

Current beat stock C in all three trials on 17 of these 30 cases, and on
9 of 30 when each stream starts a fresh process. Encoders use different
strategies from stock, so compare their times together with the output
sizes. See the [method, fast build, sizes and causes](PERFORMANCE.md#c70-current-main-against-c69)
and [raw results](C70.tsv). The DD server comparisons below predate this
work and were not repeated. These numbers are for e1e6653 with wtime-aot v0.18.33.

### C65 · DD memory at matching request boundaries

**Release used 186.7 MiB versus stock DD’s 143.3 MiB** at the highest
sampled gzip PSS. PSS divides shared pages among the processes using
them. Adding up each worker’s RSS made the difference look much larger.
The staged server has four child processes. Stock uses threads in one
process. Both had five threads during gzip.

![Proportional resident memory for both DD servers in MiB, C64 / stock. -O0 Ready 110.5 / 131.0. -O0 Identity 140.1 / 141.7. -O0 Gzip 157.8 / 143.2. -O2 Ready 138.6 / 131.1. -O2 Identity 168.3 / 141.9. -O2 Gzip 186.7 / 143.3.](docs/benchmarks/dd-gzip-pss.svg)

Release PSS rose 48.0 MiB from readiness, versus 12.2 MiB for stock.
After the responses drained, executable file mappings alone accounted
for 25.4 MiB more in release. The two encoder workers added 9.5 MiB
of anonymous memory between the identity and gzip phases, including
runtime overhead. These are whole-server measurements on the C64
workload. Sampled peaks can miss brief allocations.

See [private bytes and the mapping breakdown](SPEC.md#c65-attribution),
[process-tree samples](C65.tsv), [isolated writer allocations](C65-owner.tsv)
and [reproduction](SPEC.md#c65-reproduction).

The [writer initialization trial](SPEC.md#c66--rejected-writer-initialization-trial)
saved about 4 MiB in release. Its CPU advantage disappeared under
concurrent load and its release throughput trailed C64 in both series.
The shipped source keeps C64.

### C64 · Fewer idle gzip writers

DD cycles through eight route IDs per encoder process. Previously a
single stream could leave all eight writers allocated. **One active
stream now needs one writer**, even as its route changes. A writer's
size is unchanged. The [smaller history trial](SPEC.md#c63--rejected-history-and-filter-experiments)
cost CPU and was rejected.

![DD two-client gzip CPU milliseconds per request, C64 / C60 / stock DD. -O0 paired 11.454 / 11.458 / 9.517. -O0 serial 11.090 / 10.925 / 9.089. -O2 paired 8.945 / 9.014 / 9.949. -O2 serial 8.817 / 8.835 / 9.970.](docs/benchmarks/dd-gzip-cpu.svg)

The table compares **C64 / C60 / native stock DD** on the same
two-client, level-two, eight-flush 256 KiB workload. Each row covers
720 responses per arm. Paired ran the two profiles on disjoint CPU
pairs at the same time. Serial ran one profile at a time. Peak sums
per-process lifetime RSS high-water marks and counts shared pages
more than once.

| Profile | Run | Total server CPU (ms) | Peak sum (KiB) | Requests/s |
|---|---|---:|---:|---:|
| `-O0` | paired | 8247.23 / 8249.58 / 6851.97 | 573884 / 583240 / 147888 | 125.52 / 120.01 / 146.87 |
| `-O0` | serial | 7985.11 / 7865.90 / 6543.86 | 573844 / 583376 / 147564 | 132.97 / 131.32 / 158.20 |
| `-O2` | paired | 6440.35 / 6489.99 / 7163.59 | 603264 / 614760 / 147864 | 153.15 / 150.57 / 143.91 |
| `-O2` | serial | 6347.89 / 6361.04 / 7178.71 | 605312 / 612700 / 147684 | 153.76 / 154.33 / 145.99 |

**Release beat stock on throughput and median latency in all six
original-input trials.** It won p95 in three. Fast lost on throughput
in all six. Against C60 the main benefit was memory, with 7.2–11.2 MiB
lower summed high-water marks. CPU changed little. The two Goose
versions emitted identical 262,284-byte gzip streams. Their fast and
release ELF sizes stayed at 20,281,068 and 58,927,068 bytes respectively.

See [latencies and neighboring inputs](SPEC.md#c64-measured-results),
[reproduction](SPEC.md#c64-reproduction) and [raw results](C64.tsv).
These runs use the staged server on a shared host.

### Streaming gzip against native stock DD

**C60 release beat stock DD in two-client throughput and p95 in all
three runs.** Across equal request counts, release served 165.87 vs
150.82 requests/s, a 10% lead. Fast lost, at 120.07 vs 151.93. The
previous Goose version reached 164.87 in release and 140.42 in fast.
The change improved release p95 over that version in all three trials,
with a margin of just 0.077 ms in B.

The [C60 comparison](SPEC.md#c60--single-piece-owner-output-and-literal-pairs)
replayed the same public DD request on two logical CPUs with two clients.
Each arm served 240 checked responses per run. Each response held
256 KiB before level-two gzip, with eight sync flushes and a finish.
Both Goose versions emitted **identical bytes**. Stock differed only
in the gzip OS byte. Each writer still uses a 256 KiB match filter.
The worker now writes small pieces directly to the result buffer.

![Two-client gzip p95, Goose versus stock DD. -O0 · Run A 19.686 versus 14.618 ms. -O0 · Run B 28.617 versus 19.783 ms. -O0 · Run C 17.205 versus 15.032 ms. -O2 · Run A 14.143 versus 16.009 ms. -O2 · Run B 13.443 versus 14.794 ms. -O2 · Run C 14.099 versus 18.686 ms.](docs/benchmarks/dd-gzip-p95.svg)

Each cell lists **C60 / C59 / native stock DD**. Latencies are per
response. Request rates include both clients.

| Build | Run | p50 (ms) | p95 (ms) | Requests/s |
|---|---|---:|---:|---:|
| `-O0` | A | 13.498 / 11.471 / 11.333 | 19.686 / 16.467 / 14.618 | 133.416 / 156.867 / 159.97 |
| `-O0` | B | 17.877 / 15.203 / 12.504 | 28.617 / 22.771 / 19.783 | 95.764 / 118.38 / 138.575 |
| `-O0` | C | 13.45 / 12.648 / 11.683 | 17.205 / 16.136 / 15.032 | 141.87 / 152.861 / 159.281 |
| `-O2` | A | 11.206 / 11.727 / 12.153 | 14.143 / 16.221 / 16.009 | 165.016 / 158.465 / 145.147 |
| `-O2` | B | 10.628 / 10.59 / 11.789 | 13.443 / 13.52 / 14.794 | 172.254 / 170.464 / 159.342 |
| `-O2` | C | 11.179 / 11.491 / 12.397 | 14.099 / 14.876 / 18.686 | 160.74 / 166.142 / 148.688 |

The [raw results](C60.tsv) also include one client, identity responses,
CPU and wire digests. The [reproduction notes](SPEC.md#c60-results)
pin the implementation, both stock builds and all tools. These trials
measure end-to-end HTTP service on a shared host. A [follow-up
probe](SPEC.md#c61--shared-chain-probe-trial-rejected) improved the
isolated fast encoder but lost two release runs to stock. Its [six
trials](C61.tsv) remain separate. C64 retains C60’s DEFLATE algorithm.

<details>
<summary>C62 · Fast-build improvement and its compiler cost</summary>

With two clients the fast experiment served **146.08 requests/s**,
compared with 128.31 for C60 and 148.66 for stock DD. Fast p95 improved over C60
in every run but still lost to stock. Its ELF grew from 20.3 to
56.1 MB. Release C60 served 167.31 vs 163.51 for the experiment and
147.85 for stock, winning on throughput and p95 against stock in
every paired run. These are fresh comparisons, separate from the
original C60 measurements. The experiment remains outside the package.

![Two-client gzip p95, trial / C60 / stock DD in milliseconds. -O0 · Run A 15.925 / 20.351 / 15.577. -O0 · Run B 18.886 / 22.523 / 17.289. -O0 · Run C 15.111 / 16.979 / 14.495. -O2 · Run A 15.124 / 13.542 / 15.708. -O2 · Run B 13.867 / 13.503 / 15.32. -O2 · Run C 15.191 / 16.69 / 17.468.](docs/benchmarks/dd-gzip-compiler.svg)

Use the [paired controls and compiler handoff](SPEC.md#c62-results-and-compiler-handoff)
and [raw numbers](C62.tsv) to reproduce this eight-flush workload.

</details>

#### C59 · Previous comparison

**Release beat native stock DD on throughput with one and two clients
in all three runs.** With two clients it served 145.51 versus 124.55
requests/s overall, a 16.8% gain. Median latency was lower in each run,
but p95 was lower only in A. Fast trailed stock with two clients in all
three runs.

The encoder now skips impossible match searches and sorts
dense Huffman counts in linear time. It uses 256 KiB more per resident
DEFLATE writer.

The [C59 comparison](SPEC.md#c59--greedy-match-rejection-and-dense-alphabets)
used a restored DD public route on two logical CPUs. Both servers ran
the same guest and served the same body over loopback. Level-two gzip
with eight flushes turned 262,144 source bytes into 262,284 bytes on both
paths. Only the gzip OS byte differed from stock. The prior Goose and new
Goose streams were byte-identical. Stock decoding recovered the same body.

![Pooled gzip throughput for Goose and stock DD. With two clients, release reached 145.51 versus 124.55 requests per second, and fast reached 112.65 versus 126.65.](docs/benchmarks/dd-gzip.svg)

Each pair shows **Goose / stock DD**. The graph combines equal request
counts from runs A, B and C by dividing total requests by total elapsed
time. The table keeps latency percentiles separate.

| Build | Clients | Run | p50 (ms) | p95 (ms) | Requests/s |
|---|---:|---|---:|---:|---:|
| `-O0` | 1 | A | 11.753 / 11.15 | 19.153 / 18.386 | 74.033 / 77.011 |
| `-O0` | 1 | B | 11.651 / 10.436 | 15.253 / 20.783 | 80.773 / 85.766 |
| `-O0` | 1 | C | 8.486 / 9.065 | 10.639 / 11.134 | 108.817 / 106.742 |
| `-O0` | 2 | A | 15.887 / 13.299 | 25.977 / 18.714 | 104.999 / 131.045 |
| `-O0` | 2 | B | 15.319 / 13.838 | 43.03 / 40.696 | 95.57 / 102.66 |
| `-O0` | 2 | C | 12.937 / 12.121 | 15.395 / 15.238 | 150.5 / 158.364 |
| `-O2` | 1 | A | 8.953 / 9.649 | 14.369 / 13.747 | 99.787 / 80.633 |
| `-O2` | 1 | B | 8.06 / 9.003 | 13.788 / 12.443 | 115.537 / 95.696 |
| `-O2` | 1 | C | 7.466 / 9.243 | 10.727 / 13.581 | 123.165 / 98.357 |
| `-O2` | 2 | A | 11.73 / 12.695 | 17.019 / 19.405 | 158.325 / 125.666 |
| `-O2` | 2 | B | 13.739 / 17.298 | 24.222 / 22.81 | 121.89 / 108.376 |
| `-O2` | 2 | C | 11.455 / 12.426 | 15.155 / 14.744 | 164.029 / 144.889 |

The [full results](C59.tsv) include the initial C58 reproduction, the
prior encoder as a rotating control, CPU time, identity traffic and wire
digests. Each run pooled five cohorts of 24 requests per client and
server. Rates include guest execution, queues and HTTP delivery. They
exclude TLS, deployment and restart. Other work shared the machine,
including one release CPU in run B. Run C followed the other local
workflows. Treat the three runs as observations,
without a guarantee of tail latency or sustained capacity.

### Encoded size against stock Node.js codecs

This separate test encodes the **109,657-byte DD JavaScript runtime**
as one file without intermediate flushes. Both Goose builds produced the
same lengths. **All five Goose outputs are now larger than Node.js.** At
C69 Brotli (27,879 bytes) and Zstandard (29,691) were smaller, before the
[C70 speed work](PERFORMANCE.md#c70-output-size) shortened their match
search. The DEFLATE formats did not change. File size alone says nothing about encoder speed. The reference
script includes process startup and pipes for the Goose ELF while Node.js
encodes in process, so only file sizes are compared here.

![Encoded bytes for the same JavaScript file. Goose Brotli used 34,262 bytes versus 29,412 for Node.js. Goose Zstandard used 33,326 versus 31,197. Each DEFLATE format used 454 more bytes.](docs/benchmarks/dd-js-size.svg)

| Format | Goose bytes, both builds | Node.js bytes | Stock setting |
|---|---:|---:|---|
| gzip | 31,665 | 31,211 | zlib level 2 |
| Raw DEFLATE | 31,647 | 31,193 | zlib level 2 |
| zlib | 31,653 | 31,199 | zlib level 2 |
| Brotli | 34,262 | 29,412 | Quality 3, window 20 |
| Zstandard | 33,326 | 31,197 | Level 2 |

Node.js 24.22.3 supplied zlib 1.3.2.1-motley-285e94b, Brotli 1.2.1
and Zstandard 1.5.7. Encoder windows and strategies differ. The
[reference harness](tests/reference.mjs) decodes every result and
compares it with the original. Byte counts are the reported `dd-js`
ratios multiplied by 109,657 and rounded to the nearest byte.

### Reproducing both comparisons

For the C59 HTTP comparison use goose-codecs `52e0bb6d186557bfcf2154f1c17a971ec4a5f43e` and DD
`ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae`. For HTTP, use the
[stock build and digest](SPEC.md#c47--matched-public-gzip-and-identity-against-native-stock-dd)
and [balanced series](SPEC.md#c52--balanced-dd-gzip-series) with
[bench_gzip.py](integration/bench_gzip.py). Provide both stock executables,
the private Linux and SQLite histories and this repository's full history.
The restored route uses Linux `5e710baf615d9a952e5b0ee79dc5b69b424b8e49`
and SQLite `dbe93e56f897e47c2c8084ce982a833032fb070b`.

```sh
for opt in -O2 -O0 -O2 -O0 -O2 -O0; do
  cpus=0,1
  if [ "$opt" = -O2 ]; then cpus=2,3; fi
  GOOSEW_DAEMON=0 GOOSE_OPT="$opt" taskset -c "$cpus" python3 integration/bench_gzip.py \
    ../goose-linux ../goose-sqlite /path/to/stock/dd_server \
    --native-stock /path/to/native/out/dd_server --before-filter --series || exit 1
done
```

For the file measurement, use current sources with Node.js 24.22.3 on the path. The
charts and benchmark scripts live in the repository. The private source
package includes the tables in this README.

```sh
for opt in -O0 -O2; do
  GOOSEW_DAEMON=0 GOOSE_OPT="$opt" ./build.sh encode frames decode || exit 1
  node tests/reference.mjs || exit 1
done
```

## Build and run

On Linux x86-64 use Bash, curl, tar, sha256sum and glibc 2.39+ for the
build tools. [build.sh](build.sh) downloads and verifies goosew v2026.6-20
and wtime-aot v0.18.40, then caches the archives locally. The first stage
produces a direct memory64 Wasm file. The second emits a standalone ELF.
For `-O0` it also sets `CRC_FOLD` to false in a temporary copy of
[support.goose](src/codecs/support.goose). Set it yourself if you build
the library at `-O0` another way, or gzip will be slower.

```sh
./build.sh
printf 'hello\n' | ./build/encode.elf gzip | gzip -dc
./build/encode.elf br < README.md > build/readme.br
```

[encode.goose](src/encode.goose) reads stdin in 32 KiB chunks, pushes each
chunk, and finishes at EOF. Select `raw`, `gzip`, `zlib`, `br` or `zstd`. The filter
does not flush every chunk. For a live response, explicitly call flush at
each application boundary.

## As a library

Place [src/codecs](src/codecs) next to the entry point.

```goose
import std;
import codecs.stream;
import codecs.brotli;

fn main() {
    var state = codecs::encoder(codecs::GZIP);
    var out: u8[>..] = [];
    assert(codecs::push(state, "first", out) == 0);
    assert(codecs::flush(state, out) == 0);
    // Deliver out to the consumer before clearing it.
    out.clear();
    assert(codecs::push(state, "last", out) == 0);
    assert(codecs::finish(state, out) == 0);
    // Deliver out, including the trailer.
}
```

Use `codecs::encoder(codecs::RAW)` for RFC 1951, `codecs::encoder(codecs::ZLIB)`
for HTTP deflate, and `var state = codecs::Brotli {};` for br. The DEFLATE family
accepts an optional level from -2 through 9. -2 means Huffman only, -1 selects
level 6 and 0 stores uncompressed data. The default here is 2, matching DD.
Use one mutable state per stream. Avoid copying it. DEFLATE declares about
420 KiB of state. Brotli declares 32 KiB of pending input and 96 KiB of
retained match state, plus per-block scratch and caller output.

Import `codecs.zstd` and use `var state = codecs::zstd();` for RFC 8878.
Levels 1 and 2 (default) use the fast matcher and level 3 uses double-fast.
Budget about 100 KiB of state per active encoder plus scratch and output.
Flush preserves the last 33 KiB of history. The frame still declares a
128 KiB window. One stream emits one checksummed
frame with unknown content size and no dictionary.

* Push consumes the supplied slice and may produce no bytes. The bytes are
  borrowed only for this call. Use a distinct output builder.
* Flush makes all input so far decodable without ending the stream. Finish
  emits the final block and trailer. A second finish succeeds without output.
* All three append to the caller's builder and return 0 on success. A bad
  level or format is rejected on the first operation. Invalid operations,
  including a push or flush after finish, return -9.
* Send every emitted byte in order. Chunk the input and drain the output to
  limit caller memory. No asynchronous scheduling or socket ownership is
  implied.

Brotli uses Pen's prefix code encoder with a 64 KiB window. It retains
match history across blocks and application flushes. It falls back to stored blocks, flushes via empty metadata blocks
and finishes with an empty last block. No shared dictionary or quality control
is implemented. The library does not implement
DD's native encoder handle ABI. See [third-party notices](THIRD_PARTY.md).

## Verification

```sh
python3 -m venv .venv
.venv/bin/python -m pip install -r tests/requirements.txt
.venv/bin/python tests/test_stream.py
```

Tests build and run the actual filter and a binary [test driver](src/frames.goose).
They decode each push, flush and finish with independent zlib, Brotli and
Zstandard decoders. They check exact prefixes before stream end, finalization, invalid
states, empty input, repeated flushes, short and full blocks, incompressible
input, and compression of repetitive bytes. The independent decoders are
test-only dependencies.

For the opt-in [DD integration](SPEC.md#c9-dd-response-coding), run
`.venv/bin/python integration/test_dd.py`. This tests the typed streaming
adapter in a staged consumer source tree without changing DD defaults.

For the opt-in [Pen comparison](SPEC.md#c10-pen-web-export), run
`.venv/bin/python integration/test_pen.py`. Both variants use real ZIP and
sidecar files in a temporary directory, including a streamed 9.1 MB asset.

## Bounded decode

Run `./build.sh decode` then, for example,
`./build/decode.elf gzip 1048576 8388608 < input.gz > output`.
The filter streams provisional plaintext. Discard it on any nonzero exit.
The pinned CLI stdin helper fills the requested chunk or waits for EOF.
For a bidirectional pipe requiring progress after every flush pass 1 as the
read size after max_output. Library calls process each supplied slice directly.
Import `codecs.stream` and `codecs.decode` for the library.

1. Construct `var d = codecs::decoder(codecs::GZIP, max_input, max_output);`
   or choose RAW or ZLIB for deflate. For Brotli (CLI `br`) also import
   `codecs.br.reader` and `codecs.br_decode` and construct
   `var d = brread::Reader { wire_left: max_input, room: max_output, .. };`
   as in [the driver](src/decode.goose). For Zstandard (CLI `zstd`) import
   `codecs.zr.blocks` and `codecs.zs_read` and use `zsread::Reader` with
   the same fields. Use one decoder per body.
   For concatenated Zstandard set `max_frames` above one and optionally raise
   `max_window` from 8 MiB up to 64 MiB. Try `build/decode.elf zstd-sequence
   1048576 4194304 16 16777216` for up to 16 frames in a 1 MiB body with
   4 MiB total output and a 16 MiB window. See [C19](SPEC.md#c19-optional-rfc-8878-frame-sequences-and-wider-windows).
2. Call `let used, made, rc = codecs::decode(d, src, dst);`. Advance by
   used and consume only dst[..made]. DRAIN requires more output space
   with the unconsumed suffix, even if empty. A zero-length destination
   pauses progress. NEED_INPUT consumes the whole slice. END verifies the
   frame. Continue checking for trailing data until transport EOF.
3. At body EOF require `codecs::finish(d) == 0` before committing output.
   Use `codecs::cancel(d)` between calls to abort. Negative statuses are
   sticky. Discard all output on error. See [C14](SPEC.md#c14-bounded-decoding-for-http-clients).

The [private HTTPS compatibility gate](SPEC.md#c15-private-https-worker-gate)
runs a staged DD worker over loopback TCP and TLS 1.3 against libcurl.
It verifies gzip, HTTP deflate and the preselected legacy fallback.

The [DD worker gate](SPEC.md#c23-scriptw-fetch-and-representation-control)
compares a Scriptw guest with a serial HTTP control. Supply a private
goose-linux checkout to also test two process workers, blocked delivery,
cancellation and reuse. This is an isolated opt-in adapter.

The [required socket gate](SPEC.md#c26-required-linux-pairing-and-socket-delivery)
uses `python3 integration/test_transport.py --required ../goose-linux`.
It fails if the pinned Linux checkout or required tools are unavailable.

With the pinned private goose-linux checkout,
`python3 integration/test_guest_stream.py --required ../goose-linux`
exercises the DD poll loop, real suspended JS guest, lane-owned encoders,
slow sockets, resets and concurrent timeouts. See C29 in SPEC.md.

The [restored stream test](integration/test_restored.py) combines stock DD
activation and rollback with direct SQLite snapshot restore and all five
negotiated modes. See C32 in SPEC.md for its three required inputs.

For restored DD workloads see [the profile](integration/profile_restored.py)
and [the stock comparison](integration/bench_guest_stream.py) with
`--restored`. C33 in SPEC.md defines the timing boundaries and pinned controls.

[Export and replay DD responses over TLS](HTTPS_PRODUCER.md) to compare
the staged stream producer with the pinned goose-https DD client.

For native Scriptw streams and two-client fairness, see C35–C36 in
[SPEC.md](SPEC.md). The [native test](integration/test_native_stream.py)
uses a separate private Linux pin. The [mixed comparison](integration/bench_mixed.py)
requires a stock DD oracle. Neither changes the HTTPS producer pin.

For native workers serving stock deployment backups, run the
[restore and disconnect test](integration/test_native_restored.py)
and [restart comparison](integration/bench_native_restored.py) with
the same three arguments as C32. C37–C40 in [SPEC.md](SPEC.md)
cover negotiated streaming, cancellation during JavaScript execution
and rejection of stale encoder replies. These remain opt-in paired tests.

[C41](SPEC.md#c41--live-dd-generation-handoff) tests negotiated streams
across live activation, rollback and bounded retirement on one listener.
The [paired harness](integration/test_live_generation.py) requires both
private siblings and a pinned stock DD server. The stock control plane
publishes disposable snapshots. The staged native server only reads them.

[C42](SPEC.md#c42--completion-ownership-during-replacement) checks that
the two guest and two encoder workers share their generation's Linux
completion counter during C41. This requires procfs fdinfo access.

[C43](SPEC.md#c43--committed-routes-and-negotiated-delivery) repeats the
stream checks with a fresh Goose control database, interrupted checkpoint and fresh
native supervisor. Use `integration/test_control_stream.py` with the C41
arguments. Adding `--release` requires the still-blocked full DD launch.

[C44](SPEC.md#c44--https-b12-public-gzip-costs) reproduces the HTTPS
gzip fixture with `python3 tests/profile_gzip.py`. The paired restored
route measurement is `integration/bench_gzip.py` with C41 arguments.

[C45](SPEC.md#c45--two-scriptw-lanes-on-a-shared-executor) repeats C43
with a single Scriptw executor and two encoder workers. Add `--core`
before the paths.

[C46](SPEC.md#c46--strict-native-guest-registration-after-streaming)
runs the registered DD native link gate after the stream suite with
`--release`. It fails on 14 remaining imports, including the three
encoder functions. The scoped route suite alone cannot authorize release.

[C47](SPEC.md#c47--matched-public-gzip-and-identity-against-native-stock-dd)
pairs the restored producer with the digest-checked native DD server.
Add `--native-stock /path/to/native/out/dd_server` to the C44 public
benchmark. Both processes start with the same backup and serve the same
eight-part workload. See C47 for the static SQLite oracle build and
the measured CPU, latency and throughput gap.

[C48](SPEC.md#c48--executor-owned-dd-encoders) exercises the shared
DD encoder service on two forked workers, including fragmented jobs,
cancellation, stale replies and independently decoded HTTP bytes.

[C49](SPEC.md#c49--routed-dd-public-streams-and-full-link) runs that
owner in the DD public loop and reports the matched stock CPU and wire
results. This pinned selector predates the composed Linux server. Current
[Linux L59](https://github.com/mewhhaha/goose-linux/tree/2e6084b41c638944f69b9021bc09fec5c42e05e9)
runs the private HTTP and WebCrypto fixtures on its persistence binary.
The restored benchmark here uses the C49 pin throughout.

[C50](SPEC.md#c50--saturated-owner-memory) checks fragment reuse,
per-process resident high-water marks and stock gzip decoding after
384 cancelled streams across the two workers.

[C52](SPEC.md#c52--balanced-dd-gzip-series) measures the prior and
current Goose implementations and native stock DD, with identity
controls and per-cohort CPU ratios. Add `--compare --series` to C47.
Use both profiles and preserve the -O0 regression in reports.

[C53](SPEC.md#c53--dd-worker-cpu-attribution) adds a diagnostic run.
After the uninstrumented C52 series, repeat that command with `--split`.
This traces the encoding workers in a fresh disposable build. Run
`python3 integration/test_cpu_split.py` to test the trace parser alone.

[C54](SPEC.md#c54--amortized-deflate-history-maintenance) compares
against the encoder before the sliding-window change. Replace
`--compare` with `--before-slide` in C52 and C53 and run
`python3 tests/profile_gzip.py --before-slide` with full history.

### Clean local workflow replay

On Linux x86-64 with the workflow prerequisites and PyYAML available,
execute the direct job's shell steps from a clean archive of a reviewed
commit. Run from the repository root. Each profile gets its own build
directory. This uses preinstalled system tools and no GitHub Actions.
Private integrations remain visibly off in this default replay. Run the
paired commands in SPEC.md separately with authorized checkouts.

```sh
set -eo pipefail
for opt in -O0 -O2; do
  out=$(mktemp -d)
  git archive HEAD | tar -C "$out" -xf -
  (
    cd "$out"
    export GOOSE_OPT="$opt" GOOSEW_DAEMON=0
    python3 - <<'PY'
import os, subprocess, yaml
with open(".github/workflows/test.yml") as f:
    steps = yaml.safe_load(f)["jobs"]["direct"]["steps"]
for step in steps:
    script = step.get("run", "")
    if not script or script.startswith("sudo apt"):
        continue
    env = dict(os.environ, **dict.fromkeys(step.get("env", {}), "0"))
    subprocess.run(["bash", "-eo", "pipefail", "-c", script], env=env, check=True)
PY
  )
done
```

The local replay may reuse hash-verified tool archives from build/
and a preinstalled environment matching the workflow dependencies.
A successful replay does not verify hosted scheduling or private jobs.

For the [C55 queue trace](SPEC.md#c55--two-cpu-dd-scheduling-and-queue-traffic),
run C54's public series with `--before-slide --series --queue` under
`taskset -c 0,1` or two available logical CPUs. Use a separate run for
`--split`. Test trace rejection with `python3 integration/test_queue_profile.py`.

[C56](SPEC.md#c56--two-cpu-encoder-sizing) compares one and two encoder
processes without changing the installer. On two CPUs run
`python3 integration/test_native_stream.py --single ../goose-linux`
and repeat C47 with `--single --series`, then `--single --series --queue`.
The single process lost throughput in every two-client repeat.

[C57](SPEC.md#c57--bounded-notification-coalescing-rejected) records
a discarded one-token wakeup experiment on C52's unchanged workload.
Both encoder owners still notify on every published result.

See [the release matrix and reproducible private source package](READINESS.md)
for supported boundaries and outstanding acceptance gates.
