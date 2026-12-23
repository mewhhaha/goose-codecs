# Encoding contract and release gates

The external contracts are the wire formats and the consumer behavior below.
Internal APIs may change under [AGENTS.md](AGENTS.md). Output must decode
exactly. Except for defined headers and check values, byte identity with a
particular stock encoder is unnecessary.

| ID | Requirement | Required evidence |
| --- | --- | --- |
| C1 | [RFC 1951](https://www.rfc-editor.org/rfc/rfc1951) raw DEFLATE, levels -2 through 9, stored/fixed/dynamic blocks, 32 KiB history, sync flush and a final block | `test_streams` and `test_block_boundaries` decode every level and check each flushed prefix and precise EOF. |
| C2 | [RFC 1950](https://www.rfc-editor.org/rfc/rfc1950) zlib framing for HTTP deflate. CM=8, CINFO=7, FDICT clear, FCHECK and big-endian Adler-32. | C1 plus `test_standard_check_values` using 123456789. |
| C3 | [RFC 1952](https://www.rfc-editor.org/rfc/rfc1952) one gzip member, MTIME=0, no optional fields, OS=255, little-endian CRC32 and ISIZE modulo 2^32. | C1 plus `test_standard_check_values`. Inputs over 4 GiB remain unverified. |
| C4 | [RFC 7932](https://www.rfc-editor.org/rfc/rfc7932) Brotli with WBITS=16, compressed and stored blocks, metadata padding only on unaligned flush and an empty final block. | `test_streams`, `test_cli` and `test_block_boundaries` use the independent Brotli decoder. No dictionary or quality control. |
| C5 | [RFC 8878](https://www.rfc-editor.org/rfc/rfc8878) Zstandard | `test_zstd_frame` checks the empty frame, header, raw, compressed and RLE blocks, references across flushes and checksum rejection. C6–C8 apply. |
| C6 | Each push consumes the complete input. No output overwrite, no retained input slices. Flush exposes all prior input before EOF. Finish is idempotent. Reject invalid configurations and operations after finish. | `frames.goose` checks the prefix sentinel. `test_empty_and_closed`, `test_invalid_configuration`, `live.py` and `test_streams` check errors and boundaries. |
| C7 | Bounded streaming state under sustained load | `live.py` sends 512 alternating 64 KiB repeated and deterministic random records per format. Decode each before sending the next. Require Linux process peak RSS below 24 MiB for this fixture. Caller-owned output can grow without bound if never drained. |
| C8 | Direct Wasm and native x64 execution | `audit.py` traces a fresh build and checks ELF program headers. `reference.mjs` requires identical driver replies from V8 memory64 and wtime AOT. |

Decoding is covered by C14, C16, C17 and C19. No whole-system parity, throughput guarantee or
support for another native architecture is claimed. Stock tools and test
decoders may use C. None is a library or executable dependency of the shipped
encoders.

## Required harness

Run from the root with Linux x86-64, Python 3.12+, Node **24.22.3**, strace
and the [README build prerequisites](README.md). [build.sh](build.sh) checks
both download digests, requires goosew v2026.6-13 direct memory64 Wasm and uses
wtime-aot v0.18.39 x64 with guard pages. No alternative compiler is selected. Audit traces child
processes and native source/object opens and requires static ELF headers.
It does not audit the prebuilt tools' implementation.

```sh
set -e
python3 -m venv .venv
.venv/bin/python -m pip install -r tests/requirements.txt
for opt in -O0 -O2; do
    export GOOSE_OPT="$opt" GOOSEW_DAEMON=0
    .venv/bin/python tests/test_stream.py
    .venv/bin/python tests/test_decode.py
    .venv/bin/python tests/test_brotli.py
    .venv/bin/python tests/test_zstd.py
    .venv/bin/python tests/test_sequence.py
    .venv/bin/python tests/test_flush_decode.py
    .venv/bin/python tests/audit.py
    .venv/bin/python tests/live.py
    node tests/reference.mjs
done
```

No required command may be skipped. The pinned Node distribution supplies
zlib 1.3.2.1-motley-285e94b, Brotli 1.2.1 and Zstandard 1.5.7 encode/decode oracles. Python's
zlib, Brotli 1.2.0 and zstandard 0.25.0 (1.5.7) check incremental decoding independently. Deterministic
generators create fixtures in memory, including empty streams, single-byte
pushes, empty flushes, random data and 64 KiB boundaries.

## Baseline

This is the first recorded baseline, kept for history. [C70](#c70--current-main-against-c69)
measures current main.

Linux 6.18 x64, Debian 13, AMD EPYC 9V74. Traced builds of both programs with
downloaded archives and fresh tool directories took 0.72 s at -O0 and 0.77 s
at -O2. Peak resident memory in C7 at -O2 was 1,048–3,016 KiB. Median of three
optimized runs, compressed/input ratio and input MiB/s below. The Goose
measurement includes launching the native filter and pipes. Stock Node calls
are in-process with level 2 or Brotli quality 3, lgwin 20. These are end-to-end
comparisons with different overhead and window settings.

| Mode | Repeated JSON Goose / stock ratio | JSON MiB/s Goose / stock | Seeded noise MiB/s Goose / stock |
| --- | --- | --- | --- |
| gzip | .00632 / .00632 | 202 / 1283 | 30 / 51 |
| raw | .00632 / .00632 | 242 / 1896 | 31 / 44 |
| zlib | .00632 / .00632 | 206 / 1750 | 28 / 51 |
| br | .01160 / .0000194 | 156 / 967 | 29 / 481 |

The synthetic JSON repeats a short line. The original encoder rebuilt both prefix trees and match history
every block. C28 retains the history. Random input expands
slightly for all formats. Keep representation selection and fallback in the
consumer.

## Consumer acceptance gates

DD ca6dff2 requires one encoder per response, flush per non-final job, bounded
output, and explicit failure on overflow. Exclude unavailable encoders before
negotiation. Allow identity only if permitted. Never change encoding midstream.
Pen 0769b24 shares raw DEFLATE between ZIP and gzip, uses deterministic gzip
framing, and publishes sidecars only when they save at least 10 percent.
Both opt-in integrations are covered below.

### C9. DD response coding

Run `.venv/bin/python integration/test_dd.py`. The [staging helper](integration/consumer.py)
verifies DD ca6dff2 by SHA-256, extracts a disposable checkout, and selects the
real HTTP parser, representation selection, EncodeJob, Encoded, encode_work
and chunk writer. It filters unavailable encodings before preference ranking.
A mutable stream replaces the C handle, removing the need for a second handle
registry. This test is synchronous. DD's scheduler and cross-thread ownership
are outside this gate.

[The adapter](src/codecs/http.goose) writes a complete job into a fixed caller
slice, processing input in 32 KiB pieces. Discard both the stream and destination
on a negative return. Partial output must never reach the wire. The integration
checks forced one-byte destinations, buffered identity/503 decisions and
midstream abort with no successful terminal chunk. The driver models identity
and 406 handling when selection yields no codec. The encoded chunk and buffered
branches run DD's own encode_work. Independent decoders must see the precise
input after each chunk, including a chunk larger than the Brotli block.

### C10. Pen web export

Run `.venv/bin/python integration/test_pen.py`. The pinned files from
[Pen 0769b24](https://github.com/mewhhaha/pen/tree/0769b2421d0edd7bcc9ddb605de59efc80295119/pen-goose/src)
are individually hash-verified. The staging helper compiles Pen's site_file
and ZIP writer twice in an isolated tree. One uses Pen's original block
writers and the other opts into shared raw DEFLATE and Brotli. Both run as
native ELFs with a disposable directory grant. No consumer defaults change.

Fixtures include empty, 1,023- and 1,024-byte assets, seeded noise and a
9,100,000-byte streamed package. Check ZIP entries and CRCs with zipfile,
gzip and Brotli with independent decoders, exact reuse of the ZIP DEFLATE
payload inside gzip, deterministic shared output and the 10% savings rule.
A truncated package must fail without a success listing. The test supplies
sequential 1 MiB blocks through stdin in place of Pen's launcher IPC. It
does not exercise the entire editor, web build, signing or publishing steps,
or sidecar copies above 8 MiB.

In one optimized run the large synthetic asset exported in 0.225 s with
Pen's original writers (197,688 ZIP bytes), and 0.232–0.246 s with the
shared library (203,565 bytes). Each measurement includes the native process,
pipes and actual file I/O. Both selected br and gz, and both declined sidecars
for the 180,000-byte random input. This sample does not justify changing
Pen's default.

### C11. Independent fragmentation schedules

`test_seeded_segmentation` drives all five wire formats using seeds 0–7.
Each generates 48 fragments mixing empty writes, individual bytes, repeated
periods and incompressible bytes with randomly placed sync points. The
decoder must expose the exact prefix at every flush and EOF only at finish.
The seed is reported on failure. These finite schedules complement the
explicit edge cases and do not claim exhaustive coverage.

### C12. Consumer payload baselines

The same `node tests/reference.mjs` command now includes the SHA-256-checked
109,657-byte DD web runtime from ca6dff2 and the current build's direct Wasm
driver. It decodes every measured output before reporting. Ratios and rates
below use one optimized run on the baseline host. For these short inputs
process launch and pipe overhead are substantial. Compare delivered bytes
and end-to-end rates, not isolated encoder speeds.

| Format | DD JS ratio Goose / stock | DD JS MiB/s Goose / stock | Driver Wasm ratio Goose / stock | Driver MiB/s Goose / stock |
| --- | --- | --- | --- | --- |
| gzip | .289 / .285 | 18.2 / 113 | .353 / .353 | 20.8 / 105 |
| raw | .289 / .284 | 20.8 / 116 | .353 / .353 | 20.5 / 103 |
| zlib | .289 / .285 | 22.9 / 115 | .353 / .353 | 24.8 / 104 |
| br | .263 / .268 | 17.7 / 107 | .360 / .321 | 20.9 / 118 |


### C5. Zstandard profile

The encoder uses a 128 KiB window and block limit, raw or Huffman literals,
FSE sequences and a low-32-bit XXH64 trailer. No dictionary, pledged size or
multithreading. Levels 2 and 3 share the double-fast matcher.
The sliding window is necessary to compress related DD response chunks.
Independent raw blocks would lose that history. The test repeats 32 KiB of
noise across a flush and requires a compressed second block below 64 bytes.
The pinned native backend rejects gs_log2. FSE table costs therefore use
fixed-point binary logarithms in Goose, with no native math bridge.

With Zstandard included the traced two-program builds took 0.867 s (-O0)
and 0.716 s (-O2). C7 observed 6,640 KiB peak RSS for Zstandard at -O2.
One optimized run of the C12 harness at level 2 gave these results.

| Input | Ratio Goose / stock | MiB/s Goose / stock |
| --- | --- | --- |
| Repeated JSON | .000107 / .000107 | 172 / 3762 |
| Noise | 1.000025 / 1.000025 | 181 / 608 |
| DD JS | .271 / .284 | 13.7 / 264 |
| Driver Wasm | .305 / .307 | 19.1 / 241 |

The native filter is substantially slower in this comparison. Profile it
inside the consumer before recommending any default change.

### C13. DD Zstandard negotiation

C9 now stages two separate builds of DD's selection loop. In the first,
Zstandard can win over gzip and is excluded at q=0. The second explicitly
disables Zstandard before ranking. The same requests must negotiate gzip,
identity or 406 according to their alternatives. Test the buffered body
and every streamed job with stock 1.5.7, including the one-byte first job,
EOF and capacity failures. The adapter owns one state per response. Peak
concurrent DD memory and threaded worker throughput remain unmeasured.

### C14. Bounded decoding for HTTP clients

`tests/test_decode.py` and `tests/reference.mjs` run independently generated
stock zlib streams through the direct-AOT candidate. RFC 1951 raw DEFLATE,
RFC 1950 zlib (HTTP deflate) and a single RFC 1952 gzip member are supported.
Reject preset dictionaries, reserved flags, trailing bytes and concatenation.
Gzip metadata is consumed without retention. Check FHCRC, CRC32, ISIZE and
Adler-32 when applicable. All output is provisional until successful finish.

* `test_fragmentation` covers stored, fixed and dynamic codes with 1-byte
  input or output, history wrap and unaligned ends. `test_live` waits for
  each sync-flushed prefix before feeding the next. The 32 MiB run used
  472 KiB peak RSS at -O2 with a required ceiling of 24 MiB.
* `test_stock_block_schedules` uses seed 11962 for 256 mixed streams.
  Vary stock strategy, level, memory, partial-byte block boundaries, sync
  and full flush independently of the consumer's read and write sizes.
* `test_frame_end`, `test_optional_fields` and `test_invalid` exercise every
  truncated prefix of small frames, bad blocks, optional fields including
  65,535 bytes of extra data, checksums and extra input.
* `test_limits_and_cancel` covers exact budgets, excessive compressed and
  decoded bytes, cancellation before input and while draining. Budget the
  entire representation, including framing. A slice larger than remaining
  wire credit fails before consumption. A fixed 32 KiB private history can
  contain pending plaintext. The public output budget is strict. Cancellation
  is cooperative between calls. Bound each call with small borrowed slices.
* Node 24.22.3 stock gzip level 2 to Goose -O2 measured 379 MiB/s on JSON,
  337 on noise and 37 on DD JS versus stock in-process 998, 946 and 404.
  Rates include pipe overhead for the candidate. The three-program cold
  audited build took 0.716 seconds.

See C15 for the HTTPS worker over TLS, including metadata removal on
success only. C16 covers Brotli including a WOFF2 payload. C17 covers Zstandard decoding. No browser integration is claimed.

### C15. Private HTTPS worker gate

Run `python3 integration/test_https.py /path/to/goose-https` with a checkout
containing [708f4a3](https://github.com/mewhhaha/goose-https/tree/708f4a3dbea04904ed90250713f37163f712d692).
The script archives that commit into a disposable directory. It uses the
consumer's verified goosew v2026.6-5 and wtime-aot v0.15.0 x64 toolchain,
pinned goose-linux TCP transport, explicit roots and loopback TLS 1.3.
Install patch, OpenSSL, GCC
and libcurl 8.14.1 development headers for the independent DD reference.
Only the reference and its separate fallback process are compiled with GCC. Both direct-AOT profiles verify ELF headers.
The ordinary single-repo CI job does not run it. The
[paired workflow](#c71--paired-gates-in-ci) does. A C14 pass cannot establish C15.

The staged worker drains each pending compressed batch into 4 KiB output
slices before accepting another TLS record. DD requires a complete response,
so retain up to 8 MiB of provisional decoded bytes. Mark decoded only after
successful finish. DD's next_header then omits Content-Encoding and
Content-Length. Require the remaining header, body, status and URL to match
the native transfer after DD's filtering. A seeded 258,000-byte fixture
spans multiple TLS records. Truncation, trailing data, corrupt ISIZE, an
8 MiB + 1 expansion, unsupported coding and cancellation must publish only
an error. The normal identity path is also tested. No automatic retries
or production fallback switch. Keep libcurl selected outside this opt-in
scope, including stacked codings, redirects and system trust.

The fast and release runs passed with 3,371,649- and 5,885,057-byte
worker ELFs. The staged transport polls the cancellation fd and checks the
deadline between output batches. Gzip and RFC 1950 HTTP deflate use distinct
strict decoders. Reject stacked and duplicate coding fields. Compare large
chunked gzip with both the oracle and the preselected libcurl route. The
upstream worker suite counts legacy transfers to detect unintended replay.
It also exercises policy denials, certificate errors, timeout, cancellation,
preselected fallback and concurrency. The test spools the worker JSON result
to a temporary file so a full pipe cannot block TLS connection teardown.

Neither consumer checkout changes. These tests do not cover the DD event
loop, DNS, slot reuse, shared-process threading, WASI or asynchronous
interrupts within a single synchronous decode call.

### C16. Bounded RFC 7932 decoding

Use the C14 consumption, cancellation, sticky error, EOF and provisional
output rules for one standard stream. No large-window extension, external
dictionary or concatenation. Accept WBITS 10–24, all literal context modes,
static dictionary transforms, uncompressed, metadata and compressed blocks.
Check padding and trailing bytes. Brotli has no integrity checksum.
Bound retained history by the declared window (at most 16 MiB), entropy
tables by the three sets of 256 trees, input lookahead by 8 KiB and
dictionary expansion by one word. Account separately for caller buffers.

* `tests/test_brotli.py` checks stock 1.2.0 encoder settings across the
  window range and qualities 0, 4 and 11, empty and binary data, one-byte
  input and output, truncations, malformed headers and padding, budgets,
  cancellation and visible output before the next sync flush.
* The same test fetches a SHA-256 pinned Inter Latin 400 WOFF2 file from
  @fontsource/inter 5.2.8, derives its payload offset and transformed
  length from the table directory, then compares all 62,223 bytes with
  stock Brotli. WOFF2 table reconstruction and browser integration are outside
  this gate. A missing font fails the test.
* With a 20-bit window, 32 MiB of flushed data took 1,696 KiB peak RSS
  locally in -O2. Require under 24 MiB for this fixture. On DD JavaScript,
  `tests/reference.mjs` measured 18.3 MiB/s through the pipe versus 323.2
  in-process stock. Rates vary by machine.

### C17. Bounded RFC 8878 decoding

By default support a single standard Zstandard frame, including optional content size
and low-32 XXH64, raw, RLE and compressed blocks, one or four Huffman
streams, new and repeated entropy tables and cross-block matches. Reject
dictionary-ID fields, skippable and concatenated frames, and windows above
8 MiB (including single-segment content sizes above that limit). An absent
dictionary ID cannot identify a raw external dictionary. Require independently
framed input without external history. C14 consumption and cancellation apply.

* Retain at most the declared history and 128 KiB each of compressed block,
  regenerated literals and ready output, plus fixed tables, allocation
  overhead and caller buffers. Release output before reading another block.
  The input and output budgets are per frame. A block may be reconstructed
  in scratch space before its output budget check. No excess bytes are returned.
* `tests/test_zstd.py` requires python-zstandard 0.25.0 with Zstd 1.5.7,
  encoder levels -5 through 19 sampled at eight points, one-byte input and
  output, independently assembled blocks, checksum, corruption, every
  truncation of a short frame, budgets, cancellation and a 32 MiB live
  sync-flush trace. Require each prefix before sending the next and peak
  RSS below 24 MiB. Live -O2 measured 2,940 KiB on this fixture.
* `tests/reference.mjs` measures stock to Goose decoding. Local -O2 medians
  were 93.8 MiB/s on JSON, 208.8 on noise, 27.5 on DD JavaScript and 47.2
  on Wasm. Stock in-process rates were 852.6, 707.6, 534.9 and 654.8
  respectively. Pipe and process costs apply to Goose. The audited cold
  three-program build took 0.919 s. No C17 consumer integration is claimed.

### C18. Consumer output through direct decoders

The DD and Pen gates above build decode.elf in the same profile. Preserve
all independent stock checks. Candidate-to-candidate agreement alone cannot
establish interoperability.

* `integration/test_dd.py` splits the actual HTTP chunks, sends the compressed
  body of one chunk at a time to the matching direct decoder and requires
  the full corresponding plaintext before supplying another. Use concurrent
  pipe I/O, bounded waits and exact whole-frame input/output budgets.
  Require zero additional bytes after the terminal trailer. Check negotiated
  gzip, zlib (HTTP deflate), Brotli and Zstandard, including buffered Zstandard
  and gzip fallback when Zstandard is unavailable.
* `integration/test_pen.py` requires byte-for-byte recovery from the ZIP raw
  DEFLATE stream, gzip variant and Brotli variant for both original and
  opt-in Pen exports. Decode with 211-byte reads and 4,093-byte output buffers
  through the same entry used for C14, C16, C17 and C19. Include the large stdin
  case above the 8 MiB launcher threshold.

These tests replay the wire bytes and archived variants. They do not change
DD's client negotiation, Pen's exporter defaults or the accepted HTTPS
Content-Encoding set.

### C16 and C17 mixed flush schedules

`tests/test_flush_decode.py` runs seeds 921–1020 independently for each
pinned stock encoder. Mix empty pushes, runs, repeat references, prose,
binary noise and irregular flushes. Vary the candidate input and output
buffer sizes independently, including one-byte input and three-byte drains.
Both direct profiles must recover the complete byte sequence under exact
wire and output budgets. C16, C17 and C18 separately require live progress.

### C19. Optional RFC 8878 frame sequences and wider windows

`zsread::Reader` accepts `max_frames` from 1 through 65536 and `max_window`
from 1 through 67108864 bytes. Keep C17 defaults for existing callers.
Above one frame, accept standard frames and the 16 skippable frame IDs in
any order. Require at least one complete frame. Count metadata against the
frame and wire budgets and discard its payload as input arrives. Count
plaintext against one aggregate budget. Limit each advertised window
before reconstructing any block. Retain the largest history capacity for
reuse and reset all history, recent offsets, entropy validity and checksum
state between standard frames. C17 dictionary restrictions still apply.

At a frame boundary return NEED_INPUT while the frame budget permits more
input. Return END at the cap. Require finish at EOF in both cases.
A partial next header fails at EOF. Subsequent bytes beyond the cap fail
with LIMIT in sequence mode. C17 still reports TRAILING for one frame.

`tests/test_sequence.py` uses stock Zstd 1.5.7 streaming across frames,
mixed sizes, checksums, single-byte fragmentation, every cut of a second
frame, cancellation, invalid references across frames, oversized headers,
skipped payloads, and a stock-verified 9 MiB match in a 16 MiB window.

### C20. DD Zstandard performance and history reconstruction

Run `.venv/bin/python integration/bench_dd.py` in each direct profile.
Use the C9 DD staging pin and actual HTTP entry. Test buffered
src/dd_web_runtime.js and streamed wpt/expectations.json from the pinned
archive. Repeat the JS nine times for a synthetic long-match stress case.
Stream both encoders on the C18 flush schedule. Compare coded payload
bytes excluding HTTP framing against Zstd 1.5.7 level 2 with checksum
and no content size. Decode both outputs with both implementations.
Fail on mismatches. Record timing only, as hardware and startup dominate
small responses. Stock times are in-process and exclude HTTP. Candidate
times include process launch, pipe transfer and, for encoding, DD request
handling, negotiation and parsing of the returned wire.

For a paired comparison set BASELINE to the absolute path of decode.elf
built with the same profile at 3aae8a6. Local x86-64 -O2 results below
used one CPU via taskset. Decode numbers are medians across three runs
of seven-sample medians on DD-encoded frames.

| Workload | Input bytes | DD bytes | Stock bytes | Prior decode MiB/s | Bulk decode MiB/s |
| --- | ---: | ---: | ---: | ---: | ---: |
| Buffered JS | 109657 | 29691 | 31183 | 35.67 | 37.24 |
| Streamed JSON | 751473 | 41052 | 42021 | 106.28 | 117.70 |
| Repeated JS | 986913 | 30309 | 31833 | 119.00 | 152.76 |

Keep C17 and C19 limits. Split history reads and writes at the physical
wrap and expand overlap only from initialized spans. In addition to C17
stock streams, test_sequence.py checks 44 stock-verified combinations
of offsets and write cursors in a 1024-byte window. C17's 32 MiB live
train peaked at 2960 KiB here. This change leaves the encoder unchanged.

### C21. Reuse Zstandard matcher probes

The level 2 and 3 matcher now reuses its little-endian 64-bit probe across
both hashes, prefix comparisons and the one-byte-ahead repeat test. Keep
the selected match order, offsets, history, checksum and flush policy.
C5, C7, C18 and C20 remain required in both profiles.

For the optimization-specific comparison, build integration/bench_dd.py
at ca33546 and retain build/dd_entry.elf outside the tree. Set
`ENCODER_BASELINE` to its absolute path and run the C20 harness at the
new revision with the same profile. This adds 16 alternating paired
timings and requires exact HTTP response equality. Ordinary CI prints
the optional baseline status and checks the mandatory stock comparison.

On one pinned x86-64 CPU, -O2, median of three such runs, HTTP throughput
in MiB/s changed from 8.12 to 8.67 on buffered JS, 29.52 to 31.53 on
streamed JSON and 44.77 to 45.06 on repeated JS. The last difference is
small relative to run variability. All three coded lengths and HTTP bytes
matched the prior commit. See C20 for process and oracle differences.

### C19 extension. Paused delivery and table isolation

On a valid input slice a zero-length output buffer pauses a partial
skippable frame. It also prevents advancing past a completed frame into
a possible next one. Return DRAIN without consuming input. Wire budget
violations, existing errors and terminal results still take precedence.
The direct [API probe](tests/zstd_pause.goose) receives a stock payload
and independently stops at both points. The sequence harness also checks
a malformed second frame whose offsets have valid local history but whose
FSE repeat modes would require tables from a previous frame. Require
both stock and candidate to reject it.

### C22. DD representation delivery

Use [the shared adapter](integration/dd_response.goose) from the C9
HTTP driver. The caller supplies the response status, headers, body and
an exclusive delivery channel. A response owns its encoder until final
delivery or cancellation. A rejected nonfinal write must stop further
encoding. A capacity failure after headers must abort the response.
No codec handle crosses an address space. Identity preserves the
response headers, including DD's Vary policy. The C9 and C20 gates run
this path with standard output as the sink. Process-worker scheduling
requires separate evidence.

### C23. Scriptw fetch and representation control

Run `python3 integration/test_workers.py` in both profiles on x86-64
Linux. CI requires this gate. Generate a fixture Wasm module with DD's
e2e helpers, stage the pinned C9 source and call its scriptw_request,
the guest's dd_init, dd_alloc and dd_fetch through wtime, then the
original scriptw_response. The fixture extracts the body after the two
variable length fields, copies it behind status 200 and two headers,
and returns the packed response. Compare the complete HTTP bytes to
C22 without the guest. Validate independently with stock decoders.
Cover two distinct excerpts from DD's web runtime, seeded noise,
identity, all four codings, quality selection, 406, buffered fallback
or 503 on insufficient space and a broken stream after its first flush.
Audit both builds and artifacts using tests/audit.py.

### C24. Two process workers and cancellation

With a separate private goose-linux clone containing
`70e3f7ca6e51b432f5c70eea2161cc67326dadae`, run from this repo:

```sh
for opt in -O0 -O2; do
  GOOSEW_DAEMON=0 GOOSE_OPT=$opt python3 integration/test_workers.py ../goose-linux || exit 1
done
```

This requires C23 and adds the Linux repository's audited x64 link
path. The two repositories use the same pinned v2026.6-2 and v0.14.0
tools for this gate. The checkout is read through git archive. No CI
cross-repository credential is assumed. A missing pin or failed gate
fails this command. The single-repository CI explicitly omits C24.

In temporary sources, retain Linux L19's staged DD script_thread,
script_execute, guest permit and task/result queues. Deliver the HTTP
request to its lane, call scriptw_request before execution and
scriptw_response after permit release. Run C22 inline on that same
lane. The adapter replaces dispatch to DD's separate encoding pool to
keep encoder ownership local across process address spaces. No pointer
or mutable stream state travels in a packet.

Limit each lane to one request (53248 bytes including headers, 49152
body), one unacknowledged chunk and at most 61440 data bytes per
result under L21's 65536-byte packed limit. Use two result slots.
Park after headers and the first flushed byte. Require the other worker
to complete before restoring credit or sending cancellation. Expect
exact serial bytes after resume. Cancellation must end with an empty
error and no additional chunk or terminal marker. Reuse both lanes on
the next turn. Check 136 responses including a 32-turn run, trace two
successful child joins and eventfd close. Both profiles passed locally.
This tests Scriptw process ownership and explicit sink credit. TCP
backpressure, client disconnects, DD's live HTTP event loop, independent
encoding-pool scheduling and genuine shared-memory threads remain open.
Next exercise delivery to a disconnecting transport with a bounded
credit deadline and stale-request protection before reusing a lane.

### C25. Concurrent Scriptw delivery and independent native DD reference

Use C24's private checkout and Python environment on Debian 13 x86-64.
The separate test executable requires GCC 14.2 and development headers
for Brotli 1.1.0, Zstandard 1.5.7 and zlib 1.3.1. It checks the linked
codec versions. Run the following on two allowed logical CPUs (adjust
the affinity pair to match the host). CI lacks this private pairing.

```sh
for opt in -O0 -O2; do
  GOOSEW_DAEMON=0 GOOSE_OPT=$opt taskset -c 0,1 python3 integration/bench_workers.py ../goose-linux || exit 1
done
```

After both candidate build audits, compile [the test driver](tests/dd_oracle.c)
against the same pinned DD archive's host/native/encoding.c. Its only
role is an independent executable. It creates and drops a fresh native
encoder on each turn with DD's actual levels, destination sizing, flush
and finish operations. Check each flushed prefix, including the first
byte on cancellation, and the exact final decoded bytes with independent
stock decoders. Drain pending decoder output at each boundary. Verify
each worker response against the complete C23 HTTP response. No time
thresholds or byte equality between different compressors.

Example on AMD EPYC 9V74 with -O2 and the first 49152 bytes of DD's web
runtime (buffered JS) or WPT expectations (streamed JSON). Sizes exclude
HTTP framing. Rates are aggregate input MiB/s, median of three runs of
16 requests per active lane. Both profiles passed with identical coded
sizes. The -O2 traced cold build of the paired worker took 7.22 seconds
with cached archives and produced 2990331 Wasm bytes and an 8899166-byte
static ELF.

| Input | Coding | Goose bytes | Native bytes | One lane | Two lanes | Two native encoders |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| JS | br | 13139 | 13801 | 11.23 | 12.50 | 166.96 |
| JS | zstd | 13994 | 14540 | 10.38 | 18.46 | 302.56 |
| JS | gzip | 14710 | 14780 | 13.42 | 24.13 | 162.42 |
| JS | deflate | 14698 | 14768 | 13.18 | 23.90 | 159.45 |
| JSON | br | 4356 | 3995 | 13.57 | 23.99 | 205.16 |
| JSON | zstd | 3966 | 4050 | 11.61 | 14.47 | 440.56 |
| JSON | gzip | 4156 | 4157 | 14.96 | 28.94 | 378.69 |
| JSON | deflate | 4144 | 4145 | 14.07 | 28.78 | 372.59 |

Both timings include process startup and pipes. Goose also includes
Scriptw fetch, HTTP parsing, negotiation, framing, worker queues, credit
and joins. The native pair measures codec work in two concurrent
subprocesses. It excludes guest and HTTP costs. These measurements
cannot establish DD server throughput parity. Streamed Brotli used
361 extra bytes. Isolate dispatch and encoder costs on larger samples
before deciding which optimization to pursue.

### C26. Required Linux pairing and socket delivery

Use Python with tests/requirements.txt, git, strace, procfs and the
normal Linux x64 direct toolchain prerequisites. The only additional
private access needed is read-only Contents for mewhhaha/goose-linux
at the C24 pin. A local git checkout containing that commit suffices.
Use a trusted runner with the checkout already available. No credential
is passed into a build and no write scope or new secret is needed.

```sh
for opt in -O0 -O2; do
  GOOSEW_DAEMON=0 GOOSE_OPT=$opt python3 integration/test_transport.py --required ../goose-linux || exit 1
done
```

The command requires C23 and C24 before running C26. The CI equivalent
sets GOOSE_REQUIRE_LINUX=1 and GOOSE_LINUX to a provisioned checkout path.
The workflow reads the requirement from the GOOSE_REQUIRE_LINUX repository
variable. Setting it without a checkout fails closed. Standard hosted jobs
have access only to this repository. They check the negative prerequisite
case and report **NOT RUN** for actual paired execution. The missing
prerequisite check counts only as a policy test. Wrong pins, invalid policy
values, disabled assertions and missing tools cannot pass required mode.
Other private consumers and native oracle benchmarks are separate gates.

Stage Linux L22 and the same pinned DD source as C9, with C22's typed
encoder adapter. Force incremental output for every path including
/buffer. Each coding consumes at most 32768 plaintext bytes per job
and has one outstanding result per lane. The guest produces a bounded
393216-byte body. Identity also flows through the credit-controlled
chunked writer. Require each coded response to cross 65536 bytes on the
seeded high-entropy input and verify it with a stock decoder. Replay an
old generation through the real queue, stall a reader during another
request, resume, reset a different peer and expire a stalled transfer.
Require cancellation acknowledgement, subsequent service, successful
shutdown and no inherited worker sockets. Also check quality ordering
and disabled codings. The 65536-byte packed queue limit remains in force.

The gate deliberately uses a test-only socket adapter. The production
DD event loop, independent encoding pool, shared-memory workers and
native continuations remain release gates. The Wasm guest produces
its entire bounded body before network delivery starts.

### C27. Whole-request DD comparison

`GOOSEW_DAEMON=0 GOOSE_OPT=-O2 taskset -c 0,1 python3 integration/bench_transport.py ../goose-linux`

Repeat with -O0. Choose two allowed CPUs. This requires C26's private
pin and test dependencies. For the independent stock executable use
Debian 13, GCC 14.2, pkg-config, git, SQLite 3.46.1, libcurl 8.14.1,
OpenSSL 3.5.7 and the C25 codec headers and versions. A fresh run can
take several minutes. The driver first audits the candidate, then
runs DD's original build.sh server with DD_BUILD_NATIVE_GUEST=0 in
a second extraction of the same hash-verified DD archive. DD verifies
Scriptw cb962733. The same verified goosew release is used. Only the
independent stock server uses DD's C build and host libraries. It uses
the standard public CompiledWasm path, which needs no native guest
extension. An optional --oracle accepts only the exact SHA256-pinned
reference build recorded in the script. The stock process uses a
disposable data directory, a fresh local control token and loopback
listeners. No stock binary or generated guest is distributed. The recorded
digest requires static SQLite, as in C47. Use `integration/build_stock.sh
control` in the [C71](#c71--paired-gates-in-ci) container to reproduce it.

The candidate loads the same generated dd_fetch guest via L22. The
guest SHA256 is 3966150bd2cb96da0a7b62665a834c0435073ee0280e0a35d7a519762b56f4ae.
Both servers receive the same POST, headers and first 49152 bytes of
DD's web runtime. Require status 200, expected media type, negotiated
coding and all 393216 decoded bytes for every exchange. The guest only
uses the request body. The staging adapter omits production routing
and storage, uses the Scriptw interpreter queue and sends 32 KiB
flushed chunks. Stock DD negotiates a buffered response. Payload bytes
exclude HTTP framing. Latency includes connection setup through the
last response byte. Decoding and comparison occur outside timing.
No persistent HTTP connections or timing pass thresholds.

For each coding, warm each server once, then alternate ordering over
three trials of two concurrent clients with eight requests per client.
Report median aggregate decoded MiB/s and median and nearest-rank p95
in milliseconds across 48 timings per server. An illustrative -O2
run on AMD EPYC 9V74 used CPUs 0 and 1. Each server served 245 requests.
The numbers below are for the encoder at 925ea86.

| Coding | Stock / staged payload bytes | Stock / staged MiB/s | Stock / staged p50 ms | Stock / staged p95 ms |
| --- | ---: | ---: | ---: | ---: |
| identity | 393216 / 393216 | 16.78 / 18.63 | 42.27 / 38.64 | 57.75 / 53.94 |
| gzip | 117332 / 116661 | 16.93 / 15.31 | 43.17 / 48.62 | 64.72 / 62.21 |
| deflate | 117320 / 116649 | 16.74 / 14.26 | 43.81 / 50.43 | 63.12 / 70.10 |
| br | 28561 / 109464 | 17.24 / 12.51 | 43.16 / 55.53 | 64.13 / 75.72 |
| zstd | 31376 / 28619 | 16.53 / 15.03 | 44.29 / 46.55 | 68.55 / 66.79 |

The original Brotli encoder's missing cross-block search stands out on this repeated input.
The sample is too small to establish service tail latency or release
parity. The full DD event loop still has to run under direct AOT.

### C28. Retain bounded Brotli history across HTTP flushes

Keep WBITS=16 and enforce the maximum legal distance of 65520 bytes.
A stream owns its 64 KiB history ring, 128 KiB of relative hash links
and 512 KiB of absolute heads. Keep at most 64 KiB pending input.
Preserve history across stored blocks and empty metadata sync points.
Bound a match search to 32 probes. Use all 24 RFC 7932 copy lengths,
including a single match for all 65536 bytes of a meta-block. The
original DEFLATE-derived 258-byte search cap duplicated work on long
copies. The retained index avoids rebuilding a window on every flush.

Run tests/test_stream.py, tests/live.py, the DD and Pen gates and C26–27
in each profile. The new window test checks repeats at 49152, 65519,
65520, 65521 and 65536 bytes with an intervening flush. Require a small
second block only within the legal window and rotate the ring across
mixed stored and overlapping copies. Check the last four copy code
boundaries through 65536 with stock Brotli and the direct decoder.
The C7 32 MiB encoder probe peaked at 2184 KiB (-O0) and 2296 KiB
(-O2) on the test host. This includes the driver and its buffers.

Repeating C27 with the same guest and stock binary reduced the staged
Brotli payload from 109464 to 40958 bytes (62.6%). Stock DD used
28561 bytes. The other four sizes were unchanged. The C26 high-entropy
Brotli response remained larger than the packet limit at 148098 bytes.
The largest outbound payload across all five modes was 32801 bytes.
In the optimized profile the checked transport built in 6.37 seconds
with a 3027087-byte Wasm module and a 9017723-byte static ELF.

| Coding | Stock / staged MiB/s | Stock / staged p50 ms | Stock / staged p95 ms |
| --- | ---: | ---: | ---: |
| identity | 15.76 / 14.85 | 44.55 / 44.84 | 63.13 / 67.92 |
| gzip | 15.50 / 13.83 | 43.26 / 51.13 | 67.09 / 75.92 |
| deflate | 16.64 / 13.07 | 43.13 / 52.45 | 63.95 / 77.93 |
| br | 16.72 / 13.18 | 43.94 / 52.33 | 66.57 / 68.07 |
| zstd | 14.18 / 15.10 | 47.96 / 44.86 | 75.15 / 69.45 |

These are observations on shared CPUs. C27's different HTTP framing,
worker dispatch and stock Brotli window still matter. This establishes
a payload reduction on a repeated workload, without claiming a latency
win or production parity.

### C29. Incremental application output through the DD event loop

Required paired command with the C24 Linux pin and C26 prerequisites

```sh
for opt in -O0 -O2; do
  GOOSEW_DAEMON=0 GOOSE_OPT=$opt python3 integration/test_guest_stream.py --required ../goose-linux || exit 1
done
```

Hosted jobs test missing prerequisites and report the unrun pairing.
GOOSE_REQUIRE_LINUX=1 requires both C26 and C29 on a runner with the
checkout path in GOOSE_LINUX. Never forward credentials to a guest.

Run Linux L24's actual DD public connection pool, poll loop, scheduler,
Scriptw compiler and suspended interpreter in an audited direct host.
Retain DD negotiation, reserve accounting, encode_work and asynchronous
completion, including the connection generation check. Start two
encoder processes before opening the listener. Give each Scriptw lane
a FIFO for owned data and cancellation. One worker keeps the typed
codec state until finish, error or cancellation. Return credit to the
producer only after the current wire chunk drains. Keep the queue
packet cap at 64 KiB with at most 49,152 bytes of input per operation.
Retain DD's fixed reservation limit. Require zero pending and reserved
encodings at shutdown and join all four processes. Also abort the test
supervisor after receiving the first byte of an active Brotli response.
L30 must reap the server and all four adopted workers on this path.
Do not count emergency cleanup as a successful server join.

Require identity, gzip, HTTP deflate, Brotli and Zstandard. Use DD's
actual /stream guest. Decode the first chunk with an independent
decoder before reading the next. Measure the original 70 ms separation
target across the 150 ms application timer, then require exact UTF-8 and valid stream
termination. Exercise a guest that errors after sending data, refusal
when nothing is acceptable, weighted negotiation, reset and clean reuse.
Hold a 2 KiB receive window closed during a second guest fetch and then
pace reads of eight 32 KiB high-entropy application chunks. Require
the exact decoded prefix per flush. Expire two concurrent parked writers
at once, check incomplete framing and reuse. In the local optimized run
the five timer gaps were 142–148 ms and the largest observed pending
socket remainder was 12,321 bytes. This measures the user-space remainder,
excluding socket buffers, interpreter memory and codec workspaces.

One extra two-CPU stress run missed the 70 ms threshold on the
identity request immediately after a reset. Separate full runs passed
in both profiles. C35 separates the mandatory delivery proof from this
client-clock observation. Every miss reports the coding, initial delay
and observed gap. No scheduling or tail latency guarantee is made.

This staged consumer covers streamed Scriptw responses. Buffered bodies
still have separate C9 and C23 gates. No shared-address-space thread,
native guest switch, production deployment, full DD link or automatic
integration of the private host into the single-repository CI is claimed.

### C30. Matched streaming guest profile against stock DD

Use C27's pinned oracle prerequisites and C29's private host, for example

```sh
GOOSEW_DAEMON=0 GOOSE_OPT=-O2 taskset -c 0,1 python3 integration/bench_guest_stream.py ../goose-linux
```

Repeat with -O0. Use two permitted CPUs. Supply `--oracle /path/to/dd_server`
only for the SHA-verified C27 stock artifact. The stock server alone uses
the independent C toolchain. Deploy the same JS to a disposable loopback
control database. Force the interpreter, one permit, zero idle retention
and a 12 second deadline on both sides. Warm each coding, require decoded
timer output before the next application chunk and measure three alternating
batches of two clients each making three connections. The guest pulls eight
copies of the first 32768 bytes of DD's dd_web_runtime.js per response.
Verify the exact decompressed bytes of every application chunk after timing.
Count encoded payload excluding HTTP framing. Report median batch throughput,
median time to receive the first complete wire chunk and p50/p95 completion
for the 18 exchanges per coding. The harness also checks the stock slow
reader, guest error, reset and subsequent success outside the measurements.

Before the aligned-flush change, on the shared host with CPUs 0 and 1,
the optimized direct cold build took 14.61 s for 20,915,686 Wasm bytes
and a 54,659,266 byte static host. Guest SHA256 was
`fcb77302a99ed82e933e2d2eed051d3b162d93a22e285537cead398727f6c21d`.

| Coding | Stock / staged bytes | MiB/s | First chunk ms | p50 ms | p95 ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| identity | 262144 / 262144 | 1.61 / 0.54 | 216 / 629 | 308 / 931 | 476 / 1036 |
| gzip | 74622 / 74151 | 1.61 / 0.55 | 221 / 612 | 314 / 918 | 374 / 1280 |
| deflate | 74610 / 74139 | 1.48 / 0.52 | 232 / 479 | 328 / 996 | 410 / 1287 |
| br | 9421 / 9057 | 1.64 / 0.56 | 214 / 614 | 304 / 899 | 333 / 983 |
| zstd | 9968 / 9532 | 1.64 / 0.56 | 168 / 611 | 304 / 897 | 409 / 1248 |

Neither coding selection nor Brotli alone explains the host-wide latency
gap. It is already present on identity. The first complete chunk includes
guest execution and process scheduling. Profile interpreter and host
transfer costs before attributing the difference to encoder speed.
The reference uses native threads with the stock event loop and the
candidate uses the selected DD poll path with process queues. The
reference has more available Scriptw slots. The candidate sets a small
socket buffer to force short writes. The sample cannot establish tail
latency parity. C27's longer-distance data remains a separate workload.

The -O0 run took 9.09 s to build and returned identical coded sizes.
Across the five modes staged throughput was 0.65–0.68 MiB/s and stock
was 1.53–1.60 MiB/s. Both candidate profiles completed 100 requests,
including 90 overlapping requests, with zero cancellations. Keep both
profiles until instruction-level profiling explains this inversion.

### C31. Byte-aligned Brotli flush

C30 exposed two extra bytes on the 17-byte application timer response.
RFC 7932 permits consecutive complete byte-aligned meta-blocks. The
encoder can already release all their bytes, so omit empty metadata at
that boundary. Preserve metadata padding whenever bits remain pending
and keep the explicit final block. A repeated flush may produce no bytes.
The HTTP caller must continue to distinguish this from finish.

Run tests/test_stream.py including test_brotli_aligned_flush, tests/live.py,
the DD and Pen gates, C26 and C29 in both profiles. Require the decoded
prefix on every flush, an empty second flush and total framing of
9 + 14 + 1 bytes. Feed each byte separately to the direct decoder with
one output byte of room. The 32 MiB live test measured Brotli peaks of
2180 / 2296 KiB in the two profiles. C26's high-entropy response shrank
from 148098 to 148094 bytes.

Re-running C30 at -O2 returned 24 bytes for the timer on both servers
and the same 9057 staged / 9421 stock bulk sizes. First-to-second decoded
chunk separation was 147 ms staged and 152 ms stock. Staged Brotli p50
was 972 ms against 321 ms stock. The identity case also took 979 ms
against 326 ms. These timings on shared CPUs show no latency win.
Keep the bounded history and investigate the common Scriptw path before
increasing per-request workspace. This does not close C27's size gap
for repeated data separated by more than the configured history.

### C32. Negotiated streams after stock activation and rollback

Use C29 and C30 prerequisites plus read-only local access to goose-sqlite
at dbe93e56f897e47c2c8084ce982a833032fb070b. The Linux pin in C24
supplies the L26 control fixture. Run both profiles, for example

```sh
for opt in -O0 -O2; do
  GOOSEW_DAEMON=0 GOOSE_OPT=$opt python3 integration/test_restored.py ../goose-linux ../goose-sqlite /path/to/stock/dd_server || exit 1
done
```

Use the exact C27 SHA-verified stock server. Run the stock control
requests and backup API in a separate process with the hash-pinned
SQLite oracle. Check that the active version changes on rollback with
both history rows retained. Launch an audited direct host from each
isolated backup using the L25 reader and the same C29 asynchronous
stream worker selector. The only data passed to the candidate is the
closed control snapshot. Verify the routed version, a hidden worker,
incremental visibility and complete decoding of all five representations.
Also block a Zstandard client while another fetch progresses, interrupt
a gzip producer after output and reset a Brotli socket. Require queue
and socket cleanup, and unchanged database bytes. No private control
requests reach the candidate. Live publication remains outside this gate.

The single-repository CI checks missing arguments and reports C32
as omitted. On a runner provisioned with paths GOOSE_LINUX, GOOSE_SQLITE
and GOOSE_STOCK_DD, setting GOOSE_REQUIRE_RESTORED=1 as a repository
variable makes C32 required. CLI invocation always requires all three
paths. Wrong pins, missing dependencies or disabled assertions fail.
No secrets or additional workflow permissions are used.

Local -O0 and -O2 runs each served 11 requests from each of two
snapshots, with two short-write waits and one cancelled writer per
restart. The largest pending socket remainder was 12,305 bytes. The
cold audited builds took 9.57 and 16.29 seconds. The optimized binary
used 21,051,271 bytes of direct Wasm and a 55,068,775 byte static ELF.
Those results cover a trusted offline backup with the constrained
L25 configuration and the interpreted guest path.

### C33. Attributing restored DD response cost

Use the C32 inputs and tools. The Linux checkout must also contain
`3d2a742e0afb2fb75d0a230410420bb6f2d08376` for the explicit pre-L28
comparison. Both builds use the same codecs, the same DD revision,
a stock-created control snapshot and the original DD route restore.
Repeat with -O0 and -O2 on the same available CPUs.

```sh
export GOOSEW_DAEMON=0 GOOSE_OPT=-O2
set -- ../goose-linux ../goose-sqlite /path/to/stock/dd_server
taskset -c 0,1 python3 integration/profile_restored.py --baseline "$@"
taskset -c 0,1 python3 integration/profile_restored.py "$@"
taskset -c 0,1 python3 integration/bench_guest_stream.py "$1" --restored "$2" --oracle "$3"
```

The profile instruments only the staged host and keeps the wire
protocol intact. Every mode starts a fresh process, with a cold
request, three warm serial requests and two pairs of simultaneous
requests. The first pair includes the second lane's cold start.
Consume and independently verify all eight 32 KiB response chunks per
request. Check ten Scriptw exchanges, nine segment installs and nine
encoder jobs per coded response including finish. Abort on unmatched
events, extra initializations on warm serial requests or wrong bytes.
The baseline must initialize three times on the warm path.
C40 reserves the sid field for operation identity. Match all four encoder
timestamps by that identity, starting at ID issuance after the input
copy. Guest lane IDs and startup validation use separate trace numbers.

Mean milliseconds per request use a common monotonic clock across
processes. Step time includes callbacks and initialization, excludes
suspension and is distinct from installing the saved segment. Permit
time measures the wait to resume execution. Transfer time covers
submission to worker acceptance and publication to consumer dispatch,
including scheduling, packet handling, setup and wakeup delays. It
does not isolate copy bandwidth. Codec time covers encode_work alone.
Report main-loop poll time clipped to batch activity once per batch.
Worker intervals overlap polling and each other, so do not sum these
figures. Trace writes add overhead. Use the uninstrumented C30 method
with `--restored` for throughput. The stock side deploys identical JS
through its control API. C32 and the uninstrumented comparison still
check slow clients, producer faults and cancellation outside timing.
Required restored CI runs the current profile and the matched comparison.
The historical comparison is manual. No default CI access to siblings.

#### Local C33 sample

Linux x86-64, shared runner, two-CPU affinity. The measured L28 revision
was `810669c078226b2a45bd99a95ae6843781329200`. L30 changes test
supervision and leaves the event-server implementation intact. Warm serial -O2
instrumented means in milliseconds, with the old and current Linux pin.

| Coding | Old total | Old init | Current total | Current steps | Transfer | Encoder |
|---|---:|---:|---:|---:|---:|---:|
| identity | 484.22 | 258.13 | 186.28 | 179.30 | 1.58 | 0 |
| gzip | 436.77 | 244.63 | 204.35 | 188.98 | 2.74 | 7.83 |
| deflate | 471.04 | 261.13 | 191.78 | 170.48 | 4.79 | 10.13 |
| br | 432.20 | 240.83 | 213.15 | 191.81 | 6.50 | 8.59 |
| zstd | 422.26 | 237.56 | 203.27 | 188.79 | 4.77 | 2.59 |

The old host reinitialized the JS runtime after every growth of guest
memory. L28 restores the approved snapshot of private dense memory.
Warm initialization counts fell from three to zero in every row.
Serial segment install and permit waits each averaged under 0.2 ms.
Identity spent 553 ms in poll across three warm requests, overlapping
538 ms of steps. Paired identity spent 254 ms/request waiting for the
single executor and 247 ms stepping, including one new lane startup.
Changing polling cadence or expanding encoder history would leave that
contention in place. The next target is the suspendable guest path,
with the same one-permit policy and cancellation behavior.

The independent uninstrumented -O2 run used guest SHA-256
`98e7f4fe37ef53c2e2a89b177b4487ba167d35a0ac5c7c9eabd2131931c63a32`
and input `2cde4453e6a40a1533678fddce489a730e9194f9400d2473aa84e16f59df8f8f`.
Stock / staged measurements use decoded throughput and coded payload bytes.

| Coding | Bytes | MiB/s | First chunk ms | p50 ms | p95 ms |
|---|---:|---:|---:|---:|---:|
| identity | 262144 / 262144 | 1.51 / 1.27 | 229 / 89 | 318 / 359 | 369 / 697 |
| gzip | 74622 / 74151 | 1.49 / 1.42 | 226 / 94 | 330 / 342 | 444 / 916 |
| deflate | 74610 / 74139 | 1.62 / 1.26 | 217 / 94 | 311 / 353 | 350 / 600 |
| br | 9421 / 9057 | 1.61 / 1.43 | 217 / 91 | 316 / 335 | 376 / 621 |
| zstd | 9968 / 9532 | 1.62 / 1.49 | 218 / 92 | 313 / 331 | 436 / 585 |

Both profiles completed 100 staged requests with 90 parallel observations.
The -O0 candidate measured 1.57–1.67 MiB/s. These small samples are
sensitive to scheduling. With 18 timed requests per mode p95 is the
maximum. The optimized run still shows a tail latency gap. Earlier C30
and C31 measurements predate L28 and used the in-memory route.

### C34. Staged producer to HTTPS DD worker

Use [the producer contract](HTTPS_PRODUCER.md). Both profiles must
generate the same pinned 15 wire records, including incomplete HTTP
responses in each representation. Verify the production of each chunk
with the C29 stock decoders. Independently verify complete TLS replay
against DD's libcurl adapter, including header and body parity. Require
a deterministic error for truncated responses. The second half uses the
pinned HTTPS worker's vendored decoders. Test the current codec sources
separately with C29 and the decoder gates.

Local -O0/fast and -O2/release runs produced byte-identical manifests
and records, ten matching complete results and five incomplete-response
errors per profile. The producer trace found no C compiler or object
inputs. CI checks both missing-argument failures. GOOSE_REQUIRE_LINUX=1
requires capture. GOOSE_REQUIRE_HTTPS_WIRE=1 requires capture and replay,
with runner paths GOOSE_LINUX and GOOSE_HTTPS. Without these flags CI
reports omitted coverage. No checkout permissions have been added.

### C35. Prove progress before releasing a delayed producer

Run the C29 required command in both profiles. Every mode must complete
the following handshake in a new process. Reset one client, verify reuse,
then withhold all bulk body reads after its headers. Start the second
real guest. Independently decode its entire first chunk before requesting
release through another HTTP connection. The staged test's poll loop
may release the guest timer only when it sees both FETCH_TIMER and
FETCH_WRITE on different active jobs, a matching handle and a positive
unsent byte count. Both original deadlines must still be live. The
normal DD scheduler resumes the guest. Require the correct tail and
stream end before draining and verifying all eight bulk chunks. Require
exactly one cancellation, one timer and no remaining hold at shutdown.
A lost wakeup, blocked event loop or coalesced first chunk fails this
test. No elapsed-time guess triggers the release. The held JS variant
uses a 30 second timer with a 12 second request deadline. It can only
succeed through explicit release. Holding the first compressed chunk is
important because later identical input can encode to very few bytes.

Only the C29 test executable includes these controls. The normal
150 ms guest, C34 producer, HTTP capture contract and benchmarks retain
their original timing. A client may be descheduled between reads.
Record every gap below 70 ms as a warning, and set GOOSE_REQUIRE_TIMING=1
to fail on any miss. This changes no content, cancellation or flow-control
assertion. The mandatory barrier controls never run on benchmark traffic.
Both local profiles passed the five rendezvous cases, the ordinary
slow-reader and reset cases and concurrent expiry, with two Scriptw
workers and two encoder workers. CI requires them with GOOSE_REQUIRE_LINUX=1.

### C36. Native suspended streams and mixed-client fairness

The interpreted C29 comparison exhibited an initial-chunk delay on the
next competing fetch after a reset. Tracing fetch, building and built
with the C33 instrumentation on five identity rounds showed repeated
dd_init calls on alternating lanes. In the last three rounds those
initializations took about 252, 304 and 242 ms. A canceled guest's live
store must still be retired. The opt-in native selector uses L31 to
retain the worker's immutable compiled module, instantiate a fresh store
when necessary and run the same imports and suspend/resume protocol.
No change to encoder policy, deadlines, permit count, packet credit or
the interpreted fallback. C34's producer remains pinned to L30.

#### Reproduce

The private Linux checkout must contain the C24 pin and
`c9bf7c263cd6fcb88248c93b89560baeebe230a5` for L32–L35. Use C29's pinned
dependencies. The mixed comparison also requires the C27 SHA-verified
stock DD executable, used only as a separate process. Choose an available
pair of CPUs. Each command requires all arguments.

```sh
set -eu
export GOOSEW_DAEMON=0
for opt in -O0 -O2; do
  export GOOSE_OPT="$opt"
  python3 integration/test_native_stream.py ../goose-linux
  taskset -c 0,1 python3 integration/bench_mixed.py ../goose-linux --oracle /path/to/stock/dd_server
done
```

Hosted jobs test missing-input failures. GOOSE_REQUIRE_LINUX=1 runs
C29, C35, C34 capture and the native C36 functional suite on a provisioned
runner. GOOSE_REQUIRE_MIXED=1 requires both the native functional suite
and matched comparison with GOOSE_LINUX and GOOSE_STOCK_DD. No additional
permissions or consumer repository writes. Unconfigured jobs print the
omissions. These commands require Python assertions.

The native functional suite includes all five negotiation modes, C35's
explicit client release, the original 150 ms guest, four-worker emergency
cleanup, producer failure, simultaneous deadline cancellation and reuse.
The L32 trusted linker checks the full Goose build separately from the
static ELF. Each process opens a local instance of the inherited template. Reject
missing native support. There is no interpreter fallback in that selector.
This test stages the public DD server and the in-memory route. It does
not use persistent route activation, SQL or a live TLS relay.

#### Measurement boundaries

Use identical C34 JS, the same seeded 32 KiB input and two concurrent
clients. All servers have one executor permit. Each staged server has
two guest and two encoder processes. Stock DD runs its own interpreted
scheduler. Wait for data on the small-window client, leave the first
complete chunk unread and time a second request through the last byte
and independent decode. Then drain and validate the full 256 KiB bulk
response. Reset a new slow bulk client after one byte, immediately time
another complete stream and verify every flush. Require all staged
cancellations and joins, exact request counts and a bounded socket
remainder. Record dd_init counts using a single diagnostic write per
initialization on the staged paths. Rotate the order across servers.
Report an initial identity round separately, then four rounds per coding
for 20 samples per column per side. Both held and post-reset totals
include the JS timer. The first-chunk columns include prefix validation.
P95 is nearest rank, the 19th of 20 sorted samples. This small distribution
is sensitive to host load. It does not establish performance on cold
starts, arbitrary inputs or a production server.

#### Local C36 sample

Linux x86-64 on a shared runner. Each server served 84 exchanges per
profile. The two staged hosts each canceled 21 responses. P95 in ms.

| Build | Guest | During slow read | First chunk | After reset | First chunk |
|---|---|---:|---:|---:|---:|
| -O0 | stock | 313.55 | 170.27 | 313.48 | 166.11 |
| -O0 | interpreted | 486.30 | 323.01 | 221.07 | 63.44 |
| -O0 | native | 162.40 | 17.67 | 158.70 | 9.28 |
| -O2 | stock | 282.41 | 136.02 | 299.45 | 152.93 |
| -O2 | interpreted | 504.35 | 341.62 | 231.03 | 66.68 |
| -O2 | native | 162.03 | 17.41 | 159.36 | 8.79 |

The native stage removed the observed warm competing-request delay in
these runs. The interpreted stage still pays that cost. Both profiles
reported 23 native and 22 interpreted initializations. Native execution
does not avoid the reset work. The first competing request on a cold
second native lane took 766 ms at -O0 and 454 ms at -O2, versus 441
and 415 ms stock. No claim of cold parity. These measurements are for
the streamed request while a large writer waits. They exclude the cost
to fill the first writer's socket before the competing request.

An earlier -O0 interpreted run recorded a 50.45 ms Brotli gap after
reset, with a 175.15 ms initial delay. No missing or reordered bytes
occurred. The final runs had no gaps below 70 ms. The client clock
alone cannot distinguish scheduling delay from late delivery. The
mandatory C35 handshake passed in both modes of execution, across all
five representations and both profiles. Keep collecting the original
timings. Do not treat this as a worst-case bound. See C37–C40 for native
negotiated delivery from restored routes under mixed load and live
disconnect during CPU work. C34 replay still uses Linux 70e3f7c and
regenerated identical bytes and manifest in both profiles.

## C37 — native streaming on restored DD routes

Run `GOOSEW_DAEMON=0 GOOSE_OPT=-O2 python3 integration/test_native_restored.py ../goose-linux ../goose-sqlite /path/to/stock/dd_server`
in the oracle environment and repeat at -O0. The C32 required mode
`GOOSE_REQUIRE_RESTORED=1` includes this gate. Both stock DD backups pass
through L33's native startup validation and the public poll loop. A hidden
route stays private. For each version C29's independent decoders check the
first chunk before consuming the tail in all five modes. A constrained
Zstd reader, competing request, incomplete gzip response and Brotli reset
must leave no outstanding jobs or codec reservations. Check that the
control image remains byte-identical and no files are added. C34 keeps its
own producer pin. These are offline backups with no live control edits.

## C38 — cold restart and warm traffic

Use C37's checkout and oracle arguments with
`python3 integration/bench_native_restored.py ../goose-linux ../goose-sqlite /path/to/stock/dd_server`.
Set `GOOSEW_DAEMON=0` and test both optimization profiles. Required in the
C37 paired mode. Alternate order across three fresh process launches per
side. Use the same stock rollback backup, JS and Host, with one active
request at a time. Check the identity stream first, the selected version,
then a warm stream per mode. Every sample includes chunk decoding and
guest tail verification. The timed endpoint is the first decoded chunk.
Launch includes process startup and restore. Stock DD uses the private
readiness endpoint with 50 ms polling and serves its full application.
The staged host signals readiness at listen and serves only the public
subset. This is a process restart test with a warm OS file cache.

Before L35, worker opening accounted for 240–451 ms, including another
compilation of the module. Guest init took 0.4–1.2 ms. L35 compiles once
per restored key and opens a private store on inherited code. Count two
preparations, three opens, three initializations and three closes. Keep
preparation and startup in launch-to-first measurements.

Local x64 sample, two CPUs per run. Values are medians in milliseconds.
The before row used the same workload with Linux 71cf57c. The other rows
used c9bf7c2. The stock row accompanies the optimized run.

| Path | Ready | First after ready | Launch to first | Warm identity | gzip | deflate | br | zstd |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Native before, -O2 | 746.74 | 324.26 | 1071.00 | 0.48 | 1.96 | 3.67 | 2.52 | 4.42 |
| Native -O2 | 674.25 | 13.44 | 690.25 | 0.39 | 1.62 | 0.98 | 1.44 | 3.70 |
| Stock | 847.41 | 238.92 | 1086.33 | 13.37 | 13.49 | 13.72 | 13.40 | 13.70 |
| Native -O0 | 923.36 | 15.69 | 933.55 | 0.51 | 1.58 | 1.07 | 1.09 | 2.91 |

Host load and startup jitter matter. Another optimized sample took
822.11 ms launch to first. Keep C36's independent mixed-client gate.
These figures establish neither full-server parity nor a latency SLA.

## C39 — disconnect during native work with encoder credit held

C37 also deploys a disposable public Scriptw guest through the stock
API, takes a consistent backup and starts the native public loop on it.
Each request flushes a decodable first chunk, parks on a timer, emits
a console marker and enters an infinite loop. Acknowledge the entire
marker in DD's import handler. Counting fd_write calls is unreliable
because a single message may be split. Verify a health request and reset
the socket. Require the native epoch interruption and terminal cleanup
within five seconds against a 20-second deadline. Demand a fresh,
independently decoded response in the same mode immediately afterward.

Cycle all five modes four times. Require 20 cancellations and zero
deadline interrupts. Check stable PIDs, descriptors, executable mappings,
at most two mappings of drift and an 8 MiB RSS range after the first
cycle in all four workers. Require no pending/reserved encoders and a
byte-identical control backup. The explicit probe mode injects stale
guest replies and raises fuel to separate interruption from exhaustion.
The C38 benchmark omits this instrumentation.

## C40 — encoder completion ownership

Use DD's existing sid field in this Scriptw stream selector. Issue one
positive monotonic ID for each encoder operation. Track at most
ENCODE_LIMIT outstanding owners (16), including trailer operations that
may outlive their guest lane. Each completion must match the outstanding
ID, operation slot, connection index and generation-tagged TCP handle
before it may release credit or touch a response. A valid result still
goes through DD's live connection check. Never wrap the ID or transfer
an encoder pointer. Other DD consumers of sid remain outside this selector.

Run C37 in both profiles. C39 injects a previous ID, a wrong TCP
generation and a rerouted slot before each real result. Both local runs
accepted 64 encoder results and discarded 192 injected completions.
Require an empty owner table, no pending or reserved operations at
shutdown and independent byte checks before and after each reset.
Production integration still requires DD's full control, shared worker
and runtime lifecycle. C34 retains its pinned HTTPS producer contract.

## C41 — live DD generation handoff

Use the C32 stock server and Debian reference environment. The Python
interpreter must report the same SQLite source ID as the pinned Debian
3.46.1 library. Install tests/requirements.txt in its virtual environment
and invoke the python3 entry point for the native build audit.

```sh
uv venv --python /usr/bin/python3 .venv
uv pip install --python .venv/bin/python3 --only-binary :all: -r tests/requirements.txt
for opt in -O0 -O2; do
  GOOSEW_DAEMON=0 GOOSE_OPT=$opt .venv/bin/python3 integration/test_live_generation.py \
    ../goose-linux ../goose-sqlite /path/to/stock/dd_server || exit 1
done
```

Archive Linux b89d44f5115be9ab2d67db4a2fb56e06c7140583 for C41, C42 and C44.
Its read-only route restore still uses dbe93e56. The 17-binding owner
probe at SQLite 727b2db has been superseded by the separate Linux
22-binding owner gate at 2bb7bbe. C34 and C36–C40 keep
their own pins. Required mode GOOSE_REQUIRE_RESTORED=1 includes C41 and
fails on missing inputs. Ordinary hosted jobs only check rejection of
missing arguments.

Run ten alternating stock deployments and rollbacks through L38. Each
time first abort or interrupt staging and check the old route stays
public. Hold an old response open after decoding its first chunk,
activate on the same listener, verify a complete new response and then
validate the old tail and trailer. Each coding must cross in both
directions. Require declared coding, incremental visibility and complete
independent decoding. Retire all former workers. Check unchanged backup
bytes, bounded mapping and descriptor counts and no inherited listener
in the four current workers. In a separate run for every coding, confirm
the old guest entered an infinite loop after sending its first chunk.
Require exactly one epoch interrupt on the 600 ms drain deadline, an
incomplete response with no trailer and an available new route.

The original L38 run at 0034a48 across both x86-64 profiles included ten stable samples
per run and 625–661 ms from activation request through interrupt and join.
Three fresh launches per side used identical backup bytes and public
GET /healthz readiness. Alternate launch order. Measure through the first
independently decoded chunk, then check the whole body. All times below
are medians in ms. Cold includes launch and the first identity prefix.
Warm columns measure another request after readiness and the cold request.

| Profile | Side | Ready | Cold | Identity | gzip | deflate | br | zstd |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| -O0 | Native | 459.89 | 474.32 | 0.72 | 1.49 | 0.77 | 1.05 | 2.80 |
| -O0 | Stock | 408.40 | 643.58 | 17.62 | 12.84 | 13.54 | 12.45 | 12.46 |
| -O2 | Native | 310.05 | 320.91 | 0.55 | 2.08 | 0.98 | 1.15 | 3.06 |
| -O2 | Stock | 438.36 | 679.88 | 12.74 | 14.26 | 13.14 | 13.24 | 13.43 |

Small local samples on a warm filesystem, with profiles on separate
CPU pairs. Stock runs more services. No latency or release guarantee.
Only the staged native public loop runs on the candidate. Publication
still needs transactional DD control-plane integration, recovery from
committed IDs and full SQL behavior before replacement is safe.

## C42 — completion ownership during replacement

Run C41 in both profiles. The same paired command and required CI gate
now also check the worker notification lifecycle in Linux L39. Require
Linux procfs access to the fixture processes and eventfd-id in fdinfo.
Missing kernel evidence fails the paired check.

Before activation the supervisor and unarmed replacement must have no
eventfd. Check the active loop's counter ID and nonblocking, CLOEXEC and
non-semaphore flags. All four worker processes must have exactly that
counter. After activation check the replacement and all its workers
against a distinct counter ID. L38 arms the replacement before pausing
the old loop. Continue decoding both streams through trailer completion.
Check CPU cancellation and generation cleanup as in C41. Guest and codec
workers enqueue before signaling through the same DD notification module.
Linux L39 tests counter saturation and the drain race independently.

Both local profiles passed ten transitions each. The 600 ms drain test
took 630–705 ms through interruption and join. At -O2 the median launch
through the first identity prefix was 341 ms native and 630 ms stock
over three starts. Use the same public health readiness and limits as C41.
No claim of complete DD persistence or shared-thread support.

## C43 — committed routes and negotiated delivery

Use the C41 environment and arguments with
`integration/test_control_stream.py`. GOOSE_REQUIRE_RESTORED=1 requires
this test too. Both private checkouts must contain the exact commits,
including SQLite b7a3c7bb77750ef1b9fb60545cf27a4fcdf778b9 and Linux
15dd7e959f1723025763bd7c48659a99f1ec261c (C49). Linux L43
audits the separate memory64 control owner and the staged DD public loop.
Goose creates control.db and its first public version in an empty directory.
Stock DD reopens committed versions. Goose reinitializes WAL sidecars.
Use real Goose SQL for the subsequent deployment, busy-reader commit,
interrupted checkpoint, recovery and rollback. Validate IDs, all nine
restore fields, stock reader snapshots and integrity before trusting the
frame. The harness transports those bytes to the native supervisor.

For identity, gzip, deflate, br and zstd independently require versions
one, two, two after interruption, two on restart, one after rollback and
one after recovery. Hold both versions' responses across each switch.
Require the first decoded chunk before releasing the guest, both final
chunks and valid trailers. Verify C42 counter ownership, distinct IDs at
handoff and retirement. Both local profiles passed all ten transitions
and thirty version observations per profile.

Pass `--release` before the paths for the strict additional executable
gate. It must fail until a single native DD executable runs the same
workload. Linux L48 registers the native guest lifecycle alongside all
22 SQL functions and completion counters. The staged controller provisions
a fresh control database. Full admin, cache and shard behavior remain
unverified.

## C44 — HTTPS B12 public gzip costs

Use the C41 environment. Run `python3 tests/profile_gzip.py` in both
profiles. Also run `python3 integration/bench_gzip.py` with the three C41
paths for the restored public route. CI runs the first and requires the
second under GOOSE_REQUIRE_RESTORED=1. Use HTTPS 002cceb B12 and the
same pinned stock DD gzip SHA-256 as the independent wire constraint.
Generate the 32 KiB request with Python Random(42).randbytes. Repeat it
eight times in one response with gzip level 2 and a sync flush after
each part. Require 262284 bytes including the trailer. Allow only the
RFC 1952 OS byte difference (portable 255, stock 3). Use the digest
to guard zlib output even when the distribution version changes.

The direct test checks incremental decoding after every call. A temporary
copy times complete routines and must produce the same 17 output sizes
and wire bytes as the ordinary audited frames binary. Charge nested block
work only once. Include all tokenization, hash insertion and search in
match time, both selection and emission in block time and sliding history
in fill time. Report elapsed time inside the encoder, excluding startup,
stream construction and stdout. Never use these timings as server CPU.
The public test instead uses uninstrumented codecs, two warmups then
20 rounds with one and two clients. Measure the public loop and four
persistent worker process CPU clocks together per round, divided by
requests. Check unchanged workers, status, coding and bytes. Include
read time in client latency and exclude Python from server CPU.
Stock supplies the deployment backup. This measures the staged native
side only. C47 adds the native stock DD comparison from HTTPS B12.

At cdcdd56 on this x86-64 workspace, direct -O2 took 7.09 ms including
6.11 match, 0.38 block, 0.30 fill and 0.21 CRC (CPU 3). Public -O2
on CPUs 0–3 took median 16.76 and 15.86 ms CPU per gzip request for
one and two clients. Identity took 1.05 and 1.23 ms. The controller
observed all 1056 emissions and 134 served requests with zero cancellations.

### Greedy literal runs

Only levels 1–3 batch literal decisions. Maintain the rolling three-byte
prefix, hash chain and token frequency at every position. Stop at the
same lookahead and token limits or before a possible match. Every
candidate excluded by the fast path must differ in its first byte or
fall outside the original search budget or distance. Resolve ambiguous
positions with the unchanged matcher. Leave lazy parsing, stored
blocks, block selection and checksum policy alone. No new history,
unbounded buffering, flush deferral or entropy-based bypass.

The stream test constructs 34 distinct colliding prefixes, varies the
chain depth across the 4, 8 and 32 search limits, splits real matches
and slides the window. Decode with zlib and compare all call lengths,
statuses and bytes against the pre-change 8432aab transcripts. Both
profiles also reproduced the complete HTTPS C34 manifest including
the interrupted streams, SHA-256
f9e9906c1029b1414eea2eaf90296f533bd44f9e4917bddac6c76ac7b26dce31.

Local -O2 after batching took 4.89 ms total, 3.90 match, 0.41 block,
0.28 fill and 0.21 CRC. Public CPU fell to 11.15 and 10.73 ms per
gzip request (one and two clients). Identity measured 1.33 and
1.47 ms. Median gzip client time was 11.75 and 11.98 ms, with p95
14.41 and 13.80 ms. Same affinity and workload as above, separate
runs on shared hardware. These samples establish the direction here.
They do not establish parity with the native stock server or measure
TLS. Repeat HTTPS B12 with the new producer pin for that comparison.

## C45 — two Scriptw lanes on a shared executor

Run C43 with `--core` before the three paths. Use the same Linux
1aaea97 pin for both selectors. GOOSE_REQUIRE_RESTORED=1 requires both
and uses the existing read-only prerequisites. C41 and C44 retain
separate pins. L47 moves native acquisition to the receiving executor.
Require three child processes for each committed generation (two encoder
workers and one script_core), and exactly one shared completion counter.
The ordinary C43 gate still expects four. Never infer pool size from
the observed number.

Both local profiles passed all five modes with each configuration,
including live old and new responses and all six deployment observations.
The supervisor never owns the generation's counter. The retired pool
must vanish and the active pool must not retain the control or listener
socket. This tests committed public route selection and trailers.
Post-fork cache fills and the unified DD admin server remain unavailable.

## C46 — strict native guest registration after streaming

Run C43 with `--release` or `--release --core`. Reuse both private
checkouts, the stock DD oracle and the same direct build profile.
After the five successful negotiated-mode tests, require Linux L48's
strict link check on the real DD entry. This uses the private native
driver and a separate lifecycle probe. Fail closed on missing inputs,
a failed probe, any change to the blocked ABI or an untested full ELF.

At 1aaea97 the separate probe passed 32 responses with two native
guests in both profiles. L48 rejected the actual server before emitting
an ELF. It lacks six HTTP functions, five EVP functions and three
encoding functions. The ordinary paired checks exercise both stream
pools. They never establish full-server readiness.

The remaining encoder API consists of dd_encoder_new(codec),
dd_encoder_write(handle, input, length, output, capacity, finish) and
dd_encoder_drop(handle). The staged path has typed FIFO owners and
retains each stream on its executor. Stock DD distributes jobs to a
shared queue and can drop a handle on the event-loop side. Before
replacing that API, route stream parts, cancellation and finalization
to one owner. Check buffered responses and JS stream jobs as well as
Scriptw lanes, including jobs larger than the 64 KiB queue envelope.
Preserve the current admission and fallback behavior. An address sent
across processes cannot represent a live encoder.

## C47 — matched public gzip and identity against native stock DD

C44 remains runnable with its three inputs. Add a fourth executable
with `--native-stock` for the paired B12 workload. Use Linux x86-64,
four available CPUs and the C41 prerequisites. Run both direct profiles.

```sh
GOOSEW_DAEMON=0 GOOSE_OPT=-O2 taskset -c 0-3 python3 integration/bench_gzip.py \
  ../goose-linux ../goose-sqlite /path/to/stock/dd_server \
  --native-stock /path/to/native/out/dd_server
```

The stock executable is an independent reference only. Build the
unmodified DD archive ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae
(SHA-256 abc1b96ae7ce0fb84e089784c224b0df8a245bd7c0c85ed899104c989a560f67)
on Debian 13 following HTTPS 002cceb D15. Use GCC 14.2.0, libcurl
8.14.1, OpenSSL 3.5.7, Brotli 1.1.0, Zstandard 1.5.7 and zlib 1.3.1.
The digest requires **static SQLite**. Extract libsqlite3-dev
3.46.1-7+deb13u2 amd64 (deb SHA-256
56e1945d52292b506c1f0bcb77543fea289ccee857c478dcddded40226e1594d)
into a temporary directory without the shared runtime. Export CPATH
to its usr/include, LIBRARY_PATH to its usr/lib/x86_64-linux-gnu and
PKG_CONFIG_PATH to the pkgconfig subdirectory there. Use the pinned
goosew v2026.6-2 absolute path in GOOSEW. Unset WTIME_AOT, start with
an empty DD toolchain directory and let build.sh check its own archives.

```sh
GOOSEW_DAEMON=0 DD_BUILD_NATIVE_GUEST=1 CC=gcc DD_FAST=0 ./build.sh server
echo '66bd5d60e745894054f29821fa8703803c3e8af39f1d7f07f248a19c0edfb619  out/dd_server' | sha256sum -c -
```

The harness rejects a different digest before timing. The original
38ab9ebc control oracle still creates the backup. Use identical copies
for both servers. Require native Scriptw, no response memoization,
idle retention zero and 3500 ms deadlines. Alternate the first arm on
each turn. Exclude two warmup rounds and collect twenty rounds per
coding and client count. Require identity and gzip wire equality to
the corresponding C44 oracle on every request. Decode gzip separately
after timing the read. Include all stock threads and the restored owner
and its four verified children in process CPU. Measure aggregate request
rate over the sum of batch times from submission to last body receipt.
Report latency from each request start to body receipt.

Set GOOSE_REQUIRE_NATIVE_DD=1 alongside GOOSE_REQUIRE_RESTORED=1 and
provide GOOSE_NATIVE_DD on the paired runner. Missing inputs must fail.
Hosted CI checks rejection of a wrong oracle and reports when the full
comparison did not run. Keep the C34 HTTPS producer pin independent.

Both profiles passed the paired run with the expected 262,144 identity
bytes and 262,284 gzip bytes per request. Each candidate handled 134
requests, emitted 1,056 data parts and reported no cancellations.
One local -O2 run on CPUs 0–3 measured the following. CPU and latency
are milliseconds per request. These shared-host samples are evidence,
not timing assertions.

| Clients | Coding | Server | Median CPU | Median latency | p95 latency | Requests/s |
|---:|---|---|---:|---:|---:|---:|
| 1 | identity | stock | 1.801 | 1.969 | 2.905 | 501.8 |
| 1 | identity | restored | 1.355 | 1.625 | 4.328 | 473.6 |
| 1 | gzip | stock | 8.368 | 8.940 | 10.437 | 109.3 |
| 1 | gzip | restored | 11.062 | 11.713 | 16.939 | 79.1 |
| 2 | identity | stock | 1.598 | 2.633 | 3.365 | 693.2 |
| 2 | identity | restored | 1.564 | 2.981 | 3.605 | 671.8 |
| 2 | gzip | stock | 9.580 | 11.581 | 20.395 | 152.1 |
| 2 | gzip | restored | 12.268 | 13.631 | 20.535 | 134.4 |

The remaining gzip CPU gap was about 2.7 ms at both concurrency levels.
The comparison includes the producer and packet path, excluding TLS.
Measure producer CPU and queue copies separately on this identical
workload before attributing the difference to either layer.

## C48 — executor-owned DD encoders

Use Linux 5e710baf615d9a952e5b0ee79dc5b69b424b8e49 and DD ca6dff2.
Run `python3 integration/test_owner.py ../goose-linux` with the C41
environment in both profiles. GOOSE_REQUIRE_LINUX=1 requires this
private check. The Linux build auditor checks the direct tool trace
and static ELF independently. The test invokes DD's encode_work with
the same provider used by integration/dd_owner.py in the server selector.

* Replace all three C calls with typed native Goose operations. Two
  persistent executors own up to eight live codec states each. Slot
  storage is reused only after a full codec reinitialization. A short
  output or failed write invalidates the stream. No pointer or reusable
  instance ID crosses a queue. Templates for both contexts live only
  in the disposable DD tree.
* Serialize assignments in the event loop. Bind the rotating operation
  token to connection index, TCP generation, JS sid, Scriptw slot and
  codec. Terminal work and failure release in the worker. A disconnect
  after a completion sends a FIFO drop. While a part is in flight DD
  owns cancellation at completion. Ignore stale drops, reject duplicate
  submissions and check the operation and fragment number before taking
  credit. Drain before shutdown and join both owners.
* Preserve DD's 16 reservations and 16 MiB buffered admission. Apply a
  16 MiB per-job ceiling to stream parts. Oversize parts produce a failed
  result with no final chunk. Split input and output into at most 49,152
  data bytes per frame, one credit per operation. Keep the 65,536 byte
  queue limit. Reuse page chains for fragments, independent of stream
  length. The worker assembles one whole DD job before calling the
  bounded writer. Peak storage depends on admitted bytes and concurrency.
  This is not a 48 KiB per-request memory claim.
* Require eight cycles of full saturation, refusal of a seventeenth
  route, duplicate cancellation, stale generation handling and clean
  joins. For each negotiated codec independently decode two JS parts
  of 270,123 bytes each and a buffered HTTP response of the same size.
  Check HTTP headers and content length. Exercise oversize rejection
  after a stream is active. Both direct profiles passed locally.

C48 tests the job boundary. Public socket timing, full-server binding
and a real JS runtime remain distinct integration gates.

## C49 — routed DD public streams and full link

Use the C36 runner with `integration/test_native_stream.py --routed ../goose-linux`
and C48's Linux pin. Preserve the C34 producer hooks used by HTTPS.
GOOSE_REQUIRE_LINUX=1 requires both. Run C43 and C46 again with the
updated L51 and SQLite pins above. The release command also needs local
Git history containing eebb064cd85299176fb1c410e9edee93063731c3.
The three full DD encoder imports are now replaced at their real call
sites. Both release profiles exit 1 with six HTTP and five EVP imports
still unbound. There is no full DD executable or JS runtime claim.

Both direct profiles passed independent decoding through suspended
production, blocked writes, resets, lane reuse and concurrent timers.
Keep the 65,536-byte queue assertion. Both the two-executor and shared
core selectors passed all five modes through replacement, interrupted
publication, restart and rollback. Each ran ten live transitions and
thirty route observations. The first routed test caught inherited
management sockets. Share the supervisor's descriptor list with the
encoder module and close both descriptors in each child before its
first receive. Retain the kernel checks on every new generation.

Repeat C47 unchanged for the routed owner. Both servers delivered
262,144 identity bytes or 262,284 gzip bytes with eight flushes and
the pinned OS byte distinction. Median CPU includes the public loop
and its four child processes. One local run in ms per request follows.

| Profile | Clients | Owner CPU | Stock CPU | Owner p95 | Stock p95 | Owner req/s | Stock req/s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| -O0 | 1 | 12.410 | 8.665 | 15.196 | 10.552 | 76.0 | 98.1 |
| -O0 | 2 | 11.507 | 7.823 | 15.483 | 10.103 | 146.8 | 209.6 |
| -O2 | 1 | 11.891 | 8.922 | 14.816 | 17.259 | 77.3 | 89.6 |
| -O2 | 2 | 10.699 | 8.650 | 12.599 | 11.278 | 162.3 | 198.1 |

Optimized identity CPU was 1.746 vs 1.949 ms for one client and
1.748 vs 1.352 ms for two. The gzip CPU gap persists. These are
restored public DD measurements, sensitive to scheduling. The stock
server ran separately as a reference. Full admin and outbound service
remain unavailable.

## C50 — saturated owner memory

Use the C48 inputs and both direct profiles. Run
`python3 integration/test_churn.py ../goose-linux` with procfs mounted.
GOOSE_REQUIRE_LINUX=1 includes this in the private matrix. Keep C48's
negative controls, audit trace, pinned archive and decoder versions.

* Saturate all 16 JS stream slots with 270,124 bytes each for 24 rounds.
  Reject job 17 at each barrier. Use a unique route prefix followed by
  seeded noise. Check connection, event handle, stream ID and increasing
  owner token every time. Cancel after the first flush on each route.
  Independently decode all 16 last-round outputs with stock zlib,
  rejecting accidental EOF, mixed data, duplicates and missing replies.
* Each input uses one credit plus five overflow pages. Require exactly
  80 allocated pages in the scheduler and all 80 on its free list after
  every round. Preserve both worker PIDs and require successful joins.
* After rounds 8, 16 and 23, pause the producer to sample Linux VmHWM
  for parent and both workers. Fail on more than 8 MiB further growth
  per process, approximately two full windows of scheduler page storage.
  This regression guard tolerates allocator variance. It does not bound
  virtual mappings or cover the largest admitted jobs.

Local x86-64 high-water readings stayed constant at all three barriers.
In KiB the parent and workers measured 16,360 / 15,556 / 15,552 for
-O0 and 16,484 / 16,076 / 16,032 for -O2. Shared pages may count in
multiple processes. The test covers gzip at this job size only.

## C51 — preserve greedy match selection while reducing probe cost

The greedy literal scanner computes the earliest legal history position
once per input byte. Test the head before loading history and check each
successor against that bound and the remaining chain budget. Keep the
depths 4, 8 and 32 at levels 1–3, unchanged window and token capacities,
and identical hash insertions. No extra table or packet capacity is needed.

* `tests/test_stream.py` constructs collisions by inverting the 32-bit
  multiplicative hash, with distinct first bytes. Exercise the probe
  limits and distances 32505, 32506 and 32507 across a window slide.
  Require stock inflate at each flush and finish and the prior SHA-256
  of all little-endian length-prefixed output segments per level.
* Keep C44's stock wire, segment boundaries and timing decomposition.
  Keep C50's 16 saturated streams over 24 rounds, cancellation, owner
  reuse and 80-page ceiling. Both profiles passed. The largest observed
  post-warmup VmHWM increase was 24 KiB.
* Run the regular checks without history in the default workflow.
  To reproduce the historical comparison, supply a checkout containing
  df9b3967f2e7cbc2e441c75cf3fb056629191ee5. Run the following from
  the test virtual environment and repeat for both optimization levels.
  Use available CPU IDs on the test host.

```sh
export GOOSEW_DAEMON=0 GOOSE_OPT=-O2
taskset -c 0 python3 tests/profile_gzip.py --compare
taskset -c 0-3 python3 integration/bench_gzip.py ../goose-linux ../goose-sqlite \
  /path/to/stock/dd_server --native-stock /path/to/native/out/dd_server --compare
```

The first command interleaves two audited native builds in seeded order,
discards five warmups per build and compares 65 pairs. Require exactly
17 segment lengths and 262284 bytes per run. Local medians in ms follow.

| Profile | Prior match + tokens | Current | Lower time in pairs | Prior total | Current total |
| --- | ---: | ---: | ---: | ---: | ---: |
| -O0 | 4.504 | 4.146 | 43/65 | 5.926 | 5.800 |
| -O2 | 4.309 | 3.843 | 55/65 | 5.502 | 4.876 |

The second command rotates the server sampled first. Compile the same
audited C49 restored DD selector twice, changing only the codec sources.
Give both and the C47 stock reference separate copies of one backup.
Require identical restored response bytes, stock agreement apart from
gzip OS, successful independent decoding, unchanged child PIDs, no
cancelled requests and full joins. Timings are evidence, never a CI gate.

One local run during other test activity, using four allowed CPUs, gave
the following gzip numbers. Each cell lists prior / current / stock.
CPU is median process ms per request, including the restored workers.

| Profile | Clients | CPU ms | Wall p95 ms | Requests/s |
| --- | ---: | ---: | ---: | ---: |
| -O0 | 1 | 12.383 / 17.163 / 8.410 | 16.726 / 22.040 / 9.759 | 73.5 / 57.5 / 111.3 |
| -O0 | 2 | 12.495 / 13.688 / 8.153 | 30.873 / 24.646 / 16.321 | 99.7 / 104.3 / 155.3 |
| -O2 | 1 | 11.409 / 11.072 / 8.698 | 15.662 / 18.576 / 13.907 | 78.3 / 74.1 / 98.4 |
| -O2 | 2 | 12.361 / 11.758 / 8.776 | 25.537 / 17.356 / 13.361 | 117.8 / 127.8 / 169.0 |

Only the isolated matcher showed a consistent improvement here. Even
the uncompressed -O0 one-client control shifted from 1.454 to 1.669 ms.
The full path remains slower than stock. Recheck the edit-profile
slowdown and single-client tail on idle hardware before attributing
them to a codec or claiming a service speedup.

A diagnostic -O0 replay with all servers and clients sharing one CPU
(`taskset -c 4`) also showed higher CPU. For one client, prior/current
medians were 12.037/12.903 ms. For two they were 10.919/11.177 ms.
Both runs drained 134 requests per restored server, including 1056
emissions and zero cancellations. This control serializes execution
and does not measure parallel throughput.

## C52 — balanced DD gzip series

Repeat the C51 public traffic command with `--compare --series` in
each profile. The series requires both git history and digest-checked
native stock. In the private workflow set GOOSE_REQUIRE_NATIVE_DD=1
and GOOSE_REQUIRE_RESTORED=1 with the C47 inputs. This checks out the
history of this project and requires the C50 source tree. The unpaired
job verifies rejection of an incomplete series and records the missing
comparison. The workflow grants no extra repository permissions.

Use the pinned C49 restored selector for both Goose
executables, switching only the codec tree. This is a steady-state
measurement of the restored public route. It excludes admission,
control-plane writes, TLS and restart. Never extrapolate these numbers
to the separately instrumented Linux persistence executable.

* Keep all three servers and the restored worker PIDs across five
  cohorts. For each mode and client count discard two warmup batches
  per cohort. Then measure 24 batches, rotating the three
  servers by position within each client count. Each runs first, middle
  and last eight times. Advance the starting position each cohort.
* Measure process CPU across each supervisor plus its children, divided
  by requests per batch. Report min, median and max of the five cohort
  medians, plus each paired ratio. Pool 120 or 240 client observations
  for nearest-rank wall p95, and divide the full count by total timed
  batch duration for requests/s. Exclude warmups from every statistic.
  Preserve identity samples, independent decoding and C51 byte checks.
* Require 782 completed requests per restored server including two
  sentinels, 780 streams, 6240 emissions, actual overlap, no cancellations
  and complete shutdown. Retain the C51 segment oracle. Timing is evidence
  only. A missing reference cannot pass this mode.

Local Linux x86-64, AMD EPYC 9V74, CPUs 0–3, quota four CPUs. Runs
used the same B12 request, eight flushes and 262284 gzip bytes. Each
cell shows **prior / current / stock**. CPU is ms per request.

| Profile | Build | Clients | Gzip CPU ms | Pooled p95 ms | Requests/s | Lower current CPU |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| -O2 | A | 1 | 10.647 / 10.306 / 8.057 | 15.528 / 14.514 / 9.648 | 83.279 / 84.11 / 113.705 | 5/5 |
| -O2 | A | 2 | 10.652 / 10.404 / 7.736 | 15.65 / 15.206 / 11.022 | 149.525 / 151.71 / 198.405 | 3/5 |
| -O2 | B | 1 | 11.068 / 10.901 / 8.465 | 16.485 / 18.301 / 14.701 | 81.589 / 76.52 / 101.947 | 5/5 |
| -O2 | B | 2 | 11.621 / 11.565 / 8.975 | 22.127 / 23.768 / 18.461 | 126.734 / 122.904 / 157.972 | 2/5 |
| -O0 | A | 1 | 11.575 / 11.875 / 8.229 | 15.841 / 14.953 / 10.607 | 78.981 / 78.204 / 112.362 | 1/5 |
| -O0 | A | 2 | 12.171 / 12.532 / 8.21 | 18.251 / 20.815 / 15.024 | 133.939 / 124.785 / 188.591 | 0/5 |
| -O0 | B | 1 | 12.115 / 12.224 / 8.53 | 15.79 / 18.487 / 13.031 | 75.3 / 72.101 / 105.272 | 0/5 |
| -O0 | B | 2 | 11.99 / 12.185 / 8.26 | 18.353 / 19.476 / 12.682 | 133.805 / 133.654 / 191.52 | 4/5 |

The two builds start independent processes on fresh backups. Each
three-way comparison uses identical copies of its own backup. The
following ratios divide current by prior gzip CPU within each cohort.
Identity CPU medians are in the same order as the first table.

| Profile | Build | Clients | Five paired ratios | Identity CPU ms |
| --- | --- | ---: | --- | --- |
| -O2 | A | 1 | 0.9688, 0.9592, 0.9684, 0.976, 0.9985 | 1.261 / 1.219 / 1.348 |
| -O2 | A | 2 | 0.9679, 0.9879, 1.0013, 1.0029, 0.9758 | 1.438 / 1.388 / 1.425 |
| -O2 | B | 1 | 0.9849, 0.9953, 0.996, 0.9695, 0.9813 | 1.228 / 1.415 / 1.844 |
| -O2 | B | 2 | 0.969, 1.0208, 0.9952, 1.0072, 1.0333 | 1.659 / 1.592 / 1.616 |
| -O0 | A | 1 | 1.0048, 1.016, 0.9964, 1.0411, 1.026 | 1.299 / 1.275 / 1.208 |
| -O0 | A | 2 | 1.0651, 1.0196, 1.0929, 1.0721, 1.0477 | 1.439 / 1.425 / 1.729 |
| -O0 | B | 1 | 1.0006, 1.0137, 1.0006, 1.0605, 1.0263 | 1.207 / 1.314 / 1.594 |
| -O0 | B | 2 | 0.9669, 0.9875, 1.0641, 0.9765, 0.9844 | 1.536 / 1.656 / 1.596 |

At -O2 the single-client CPU ratio was below one in 10/10 cohorts.
At two clients it was below one in 5/10. The direction of both p95
and throughput changed on rebuild. Stock remained faster in every
gzip comparison. At -O0 both builds show higher current median CPU
at each concurrency, including B with two clients where four paired
ratios favor current. A median of paired ratios can differ from a
ratio of medians. The edit-profile regression stays open. Measure
the encoder processes separately from the request and queue owners
before changing the search policy. No end-to-end speedup is claimed.

Cold direct host builds in seconds, prior / current, were 21.936 /
26.641 and 23.869 / 25.179 at -O2 and 10.941 / 11.975 and 10.277 /
12.910 at -O0. The current host was built first in each pair, so cache
and setup costs differ. Every restored server reported the required
counts and zero cancellations. The second run in each profile enforced
the emission counts in the harness. The first run's counts were checked
from the recorded server stats. Both profiles passed the unpaired and
missing-required-input checks locally.

## C53 — DD worker CPU attribution

Repeat C52 with `--split` in both profiles, retaining the separate
uninstrumented series for latency and throughput decisions. Use the
same digest-checked native stock server, staged restored DD loop,
backup, byte oracle and balanced traffic. Only the two restored builds
receive probes. They use the same audited direct AOT path with a
process clock syscall in the archived Linux adapter. The wire, queue
credit and worker protocol stay unchanged. This measures the public
loop after restore, excluding persistent startup, TLS and deployment.

* Sample the supervisor and four stable children by Linux process
  CPU clock around each batch. Identify both encoding workers by
  PID from their binary traces. Guest CPU covers the other two.
  Supervisor CPU includes request scheduling and socket work.
* Require eight 32768-byte writes and a finish per gzip response,
  no encoder calls on identity and no unparsed records. Count all
  warmups too. Reject unexpected senders, incomplete data, negative
  times and totals outside enclosing CPU samples. Run the parser
  tests in both default jobs. Paired required mode also runs C52 and
  C53 and fails without the inputs.
* Setup includes new or validate. Write includes push and flush or
  finish, including final drop. Use the C44 timers on private copies
  with the same CPU clock, excluding nested block work from matching.
  The remaining encoder process CPU includes queues, fragment
  handling, framing and trace overhead. It cannot distinguish queue
  service from copies or measure time asleep.
* Take independent component medians of 120 batches per concurrency
  after dividing by requests in each batch. Columns need not add.
  Diagnostic numbers include clock overhead and local contention.

Observed CPU ms per request on 34e1326 with the C53 probes follow.

| Profile | Clients | Setup | Write | Other encoder CPU | Guest | Supervisor | Match + tokens | Block | Fill | CRC | Other write |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| -O0 | 1 | .350 | 9.484 | .615 | 1.413 | 1.143 | 5.965 | 1.141 | 1.906 | .444 | .045 |
| -O0 | 2 | .342 | 9.722 | .552 | 1.332 | .892 | 6.162 | 1.118 | 1.906 | .462 | .044 |
| -O2 | 1 | .423 | 9.510 | .639 | 1.486 | .987 | 5.795 | 1.074 | 2.064 | .472 | .040 |
| -O2 | 2 | .408 | 9.435 | .620 | 1.441 | .873 | 5.803 | 1.056 | 2.023 | .448 | .039 |

Each restored process served 782 requests with 780 streams, 6240
emissions and zero cancellations. Identity median encoder CPU was
zero. Cold current and prior builds took 12.721 and 10.555 seconds
at -O0 and 30.950 and 31.187 at -O2. Prior df9b396 writes took
9.242 and 9.482 ms at -O0 and 9.989 and 9.367 ms at -O2. The -O0
regression remains visible. Packing the first byte into each match
link won only 30 of 65 standalone -O2 match pairs on each of two
builds. Drop that representation. Test amortizing hash-chain
maintenance across window slides before changing search policy.

## C54 — amortized DEFLATE history maintenance

C53 puts the largest CPU cost in matching, including token generation.
Every slide also scanned both 32768-entry match tables. Keep each
link relative to a shared origin. Move that origin by 32768 bytes on
each slide and rebase both tables once every 32 slides. This amortizes
the second cost without skipping candidate positions or budgeting
fewer probes. The packed-byte experiment in C53 did not justify the
extra representation complexity.

* Store one extra i64 per writer. The origin is a multiple of 32768,
  so the previous-link ring index stays unchanged. Convert to a local
  window position before testing a head or successor. Negative values
  are expired, including the original sentinel. No expired value can
  reach a window load. Reset the base before rebuilding a dictionary.
  At most 31 pending slides plus 65535 fit comfortably in signed i32
  positions. Rebase before inserting any position after slide 32.
* Run `tests/test_stream.py` in each direct profile. The history test
  crosses two rebases with seeded literal and repeated data at distances
  32505–32507. Keep all six greedy and lazy cases, levels 1–4, 6 and 9.
  Compare every flush and trailer with stock zlib and require 34e1326's
  digest over all length-prefixed outputs, including zero-byte replies.
  Retain C51 collision probes and C50 cancellation and memory limits.
* Run C51–C53 with `--before-slide` in place of `--compare`, including
  two freshly built uninstrumented series and a separate split run.
  This selects 34e13266129ea08cb85f74ec1de9fe791c34f098. The original
  `--compare` continues to select df9b396. Required private CI runs the
  historical control, standalone comparison, one uninstrumented and
  one traced series against 34e1326 per profile.

Both profiles passed the stream suite. All three high-water samples
were identical per process during 384 cancellations per profile.
Standalone medians in ms over 65 pairs, prior to current, follow.

| Profile | Total | Lower total in pairs | Match + tokens | Fill |
| --- | ---: | ---: | ---: | ---: |
| -O0 | 5.234 → 4.781 | 54/65 | 3.969 → 3.875 | .348 → .011 |
| -O2 | 4.873 → 4.656 | 51/65 | 3.797 → 3.926 | .337 → .011 |

The additional index arithmetic can slow individual probes. In the
-O2 standalone pairs matching alone improved only 17/65 times.
The total includes the large reduction in window maintenance. Test
shorter and compressible responses separately before generalizing.

### Restored DD measurements

Each cell with three values lists current, prior and stock in that
order. CPU is the median of the five cohort medians in ms/request.
The last column counts cohorts with lower current CPU than prior.
Runs A and B used two logical CPUs per profile with concurrent
local work. C repeated -O2 with four logical CPUs, with other
benchmarks stopped during traffic. Both builds in each run replayed
782 requests, 780 streams and 6240 emissions without cancellations.
Identity and gzip bytes were checked on every request.

| Profile | Run | Clients | CPU ms | Wall p95 ms | Requests/s | Lower CPU |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| -O0 | A | 1 | 13.11 / 12.732 / 9.029 | 31.441 / 34.804 / 28.783 | 62.393 / 54.425 / 84.232 | 2/5 |
| -O0 | A | 2 | 11.22 / 13.442 / 8.684 | 42.722 / 48.964 / 41.14 | 77.656 / 67.846 / 100.603 | 5/5 |
| -O0 | B | 1 | 10.396 / 11.94 / 8.582 | 15.638 / 17.904 / 11.834 | 78.976 / 74.357 / 85.565 | 5/5 |
| -O0 | B | 2 | 10.592 / 12.598 / 8.617 | 31.977 / 32.044 / 15.848 | 92.828 / 83.996 / 160.28 | 5/5 |
| -O2 | A | 1 | 9.032 / 10.248 / 8.002 | 17.037 / 20.386 / 25.938 | 87.493 / 73.603 / 88.552 | 5/5 |
| -O2 | A | 2 | 9.748 / 10.915 / 7.867 | 26.713 / 28.804 / 32.404 | 106.712 / 113.554 / 125.483 | 5/5 |
| -O2 | B | 1 | 10.177 / 12.949 / 9.342 | 20.254 / 29.856 / 18.772 | 73.263 / 61.066 / 79.343 | 5/5 |
| -O2 | B | 2 | 11.751 / 12.947 / 9.84 | 45.096 / 35.712 / 27.751 | 88.344 / 92.48 / 109.023 | 5/5 |
| -O2 | C | 1 | 9.012 / 10.655 / 8.045 | 12.568 / 13.809 / 10.862 | 99.589 / 84.1 / 112.591 | 5/5 |
| -O2 | C | 2 | 9.124 / 10.807 / 8.168 | 15.291 / 16.197 / 13.636 | 163.924 / 151.742 / 190.522 | 5/5 |

Cold seconds for current and prior direct builds, in run order,
follow. Current was built first. Shared machine load and cache
effects limit timing precision.

* -O0 — 16.683 / 11.763, 14.874 / 13.588.
* -O2 — 30.944 / 29.525, 26.286 / 27.451, 28.076 / 23.702.

C53 probes on a separate run gave these component medians in
ms/request. Each pair shows prior → current.

| Profile | Clients | Write | Match + tokens | Fill | Other owner | Supervisor |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| -O0 | 1 | 10.4081 → 8.4246 | 7.001 → 6.7124 | 1.803 → 0.0166 | 0.6271 → 0.6222 | 1.1108 → 1.0965 |
| -O0 | 2 | 12.6444 → 10.3548 | 8.4233 → 8.1847 | 2.1603 → 0.0195 | 0.6342 → 0.6357 | 0.9515 → 0.9062 |
| -O2 | 1 | 7.787 → 6.2638 | 4.8071 → 4.9898 | 1.7196 → 0.0145 | 0.6409 → 0.5817 | 0.9724 → 0.9558 |
| -O2 | 2 | 7.9239 → 6.3873 | 4.8538 → 5.0856 | 1.7575 → 0.0155 | 0.5635 → 0.5718 | 0.8995 → 0.9233 |

Reproduce runs A and B with `taskset -c 0,1` for -O0 and
`taskset -c 2,3` for -O2. For C use `taskset -c 0-3` alone.
The scheduler and available CPUs affect throughput. All optimized
cohorts used less CPU. Under two-CPU contention the two-client
throughput was lower in both runs, and p95 rose in B. With four CPUs
in C, two-client throughput rose 8% and p95 fell. This leaves the
constrained concurrency tradeoff open. Stock DD still used less
gzip CPU. At -O0 the single-client median regressed in A. Keep the
earlier C52 edit-profile regression visible. No claim of general
speedup or release parity follows from this workload.

## C55 — two-CPU DD scheduling and queue traffic

Run C54's restored series with `--before-slide --series --queue` on
exactly two available logical CPUs in both profiles. Use the same stock
digest, clients, identity control, balanced cohorts and gzip oracle.
Repeat with fresh builds. Keep the uninstrumented C54 timings separate.
The diagnostic injects three monotonic timestamps into staged queue
records, retains the frame and credit limits, and records completion
at dequeue before handling. Match the sequence per slot and reject
unexpected fragments, traces, byte totals or negative deltas. Default
CI tests parser failures. The required native gate runs the paired trace.

* Require 1080 and 2160 timed frames at one and two clients respectively.
  Each gzip request must have eight 32768-byte inputs plus finish, and
  exactly 262358 output bytes including HTTP chunk framing. The entity
  remains 262284 bytes. Identity must send no encoder frames.
* Measure Linux schedstat delay and slices, and minor and major faults
  across the supervisor and four stable worker PIDs per batch. Normalize
  by requests in the batch. The delay is aggregate runnable time across
  processes. It can overlap and excludes blocked time. Logical payload
  volume and faults are proxies. They do not measure physical DRAM traffic.
* Input includes send, queue wait, dequeue and the owner copy. Work
  covers the owner frame. Reply includes publication, notification and
  scheduler dequeue. No change to the 49152-byte fragment bound.

Two local series under concurrent load gave these medians in ms per
request and two-client p95 values in microseconds per frame.

| Profile | Run | Run delay 1 / 2 clients | Slices at 2 | Input | Work | Reply |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| -O0 | A | .961 / 3.567 | 49.5 | 244 | 1868 | 252 |
| -O0 | B | 1.152 / 3.924 | 47.5 | 701 | 2016 | 225 |
| -O2 | A | 1.244 / 3.786 | 48 | 866 | 1499 | 277 |
| -O2 | B | .622 / 3.607 | 48 | 301 | 1454 | 257 |

All gzip medians were six minor faults and zero major faults. Time
waiting to run increased in all four series. Keep the C54 two-client
throughput caveat. Test eliminating redundant payload copies before
considering more concurrency. These observations alone cannot separate
CPU placement, memory bandwidth and kernel wakeup contention.

## C56 — two-CPU encoder sizing

Use the C55 Linux x86-64 host pin, compiler profiles, digests and stock
B12 workload. In the isolated restored-server fixture compare two encoder
processes to one owning both eight-slot tables. Keep both guest workers,
the per-operation credit, fragment bound, negotiated response bytes and
16 stream reservations. Keep script suspension and response handling on
their original owners. The ordinary dual build and trial share the same
codec sources. The trial is never selected by the server installer.

Use C47's three paths and native stock argument under taskset with two
available logical CPUs. Run these controls in each direct profile.

1. Run integration/test_native_stream.py --single with the pinned Linux
   checkout. Require three workers on abort, slow reader, parked producer,
   stream errors, deadlines, disconnect, negotiation and reuse with stock
   decoders for all four formats.
2. Run integration/bench_gzip.py with --single --series. Compare the
   restored (single), dual and stock rows. Preserve identity controls
   and require exact candidate bytes on every request. Repeat with fresh
   builds. Use --queue on a separate run to isolate queue residence,
   scheduler delay and faults. Required native CI runs both modes.

Uninstrumented gzip with two concurrent clients, one / two encoders.
Each row consists of five balanced cohorts per implementation. Times are
local observations under concurrent builds. Throughput is requests per
second. P95 is pooled wall latency in ms.

| Profile | Run | Throughput | P95 | Stock throughput |
| --- | --- | --- | --- | ---: |
| -O0 | A | 88.6 / 98.9 | 30.0 / 25.6 | 139.2 |
| -O0 | B | 91.4 / 112.4 | 29.0 / 21.1 | 150.4 |
| -O0 | C | 89.5 / 106.4 | 30.4 / 29.4 | 139.2 |
| -O2 | A | 116.0 / 131.6 | 20.1 / 18.9 | 145.7 |
| -O2 | B | 118.5 / 140.4 | 20.5 / 17.1 | 156.4 |
| -O2 | C | 109.9 / 130.5 | 21.7 / 19.7 | 175.2 |

The final separate -O2 trace recorded 1.51 / 3.22 ms aggregate runnable
delay per request. Median input queue time moved the other way at 708 /
23 microseconds per frame. At -O0 the same measures were 1.73 / 3.73 ms
and 883 / 30 microseconds. Both sent 262144 bytes in, 262358 framed
bytes out and had a median six minor and zero major faults. The single
worker reduced runnable delay but serialized more work. Keep the two
owners. No throughput gain or physical bandwidth claim is supported.
These results do not predict native thread scheduling or other CPUs.

## C57 — bounded notification coalescing, rejected

Starting at eda743b860182a4c4433940cc51680aa1b00bca0, run C52's
two-CPU B12 --compare --series against that same revision. Keep both
encoder workers. In the first disposable build only, add one typed
EncoderNotice with an i64 tag, queue limit one, alongside WireFrame.
After publishing each result, try to queue the token. Call dd_notify
only on successful insertion. Poll away at most one token at entry to
pump_encodings before checking pending work. Preserve the original
result loop, one operation per stream and all queue bounds. The prior
build uses the original unconditional notification. No timing hooks
in either build. Each row covers five balanced cohorts of 24 two-client
rounds plus the unchanged single-client and identity controls.

Throughput in requests/s and pooled p95 wall ms, trial / unchanged.
A–C ran under concurrent builds. D and E were separate optimized
repetitions on CPUs 2–3 with Linux work on 0–1. These are local
observations on a shared machine.

| Profile | Run | Throughput | p95 | Native stock throughput |
|---|---|---|---|---:|
| -O0 | A | 67.36 / 70.35 | 35.47 / 36.23 | 105.55 |
| -O0 | B | 108.17 / 111.14 | 28.32 / 21.53 | 149.31 |
| -O0 | C | 118.12 / 116.65 | 21.19 / 21.60 | 153.90 |
| -O2 | A | 83.48 / 82.96 | 31.63 / 32.56 | 96.91 |
| -O2 | B | 112.78 / 106.87 | 26.24 / 26.66 | 144.56 |
| -O2 | C | 113.18 / 116.64 | 22.99 / 21.90 | 139.54 |
| -O2 | D | 127.07 / 120.90 | 18.86 / 17.34 | 153.05 |
| -O2 | E | 138.87 / 147.23 | 17.54 / 16.04 | 170.78 |

Both variants returned the same 262284 gzip bytes in every comparison,
SHA256 cd6e7a5422ecc9da9e2b86a1d427c62b10b23c09b152d3f1096901de5d2157f9.
Stock zlib decoded each body. All runs served 782 requests per Goose
build and emitted 6240 guest parts. In a separate -O0 diagnostic, count
one stderr marker per branch after the token decision. 3133 of 3510
encoder completions notified and 377 merged including warmups. This
instrumented count cannot predict uninstrumented timing.

Run the same disposable selector through test_native_stream.py --routed.
Both direct profiles passed parked writer, suspended timer, reset,
release and stock decode for identity and all four codings. The abort
check reaped four workers. These controls cannot establish fairness
for every interleaving. The extra queue adds locking and futex traffic.
The p95 and throughput improvements failed to repeat together, including
three consecutive optimized p95 regressions. Discard the change. Keep
the current owner and unconditional notifications. No native-thread,
larger-machine or end-to-end production speedup has been established.

## C58 — Source package and observed DD capacity

Use the [readiness matrix](READINESS.md) for release decisions. In each
direct profile run tests/test_package.py with assertions enabled. Require
the complete PACKAGE inventory, repeatable bytes in the same environment,
only regular files, all five third-party licenses and embedded Brotli data.
Reject links and out-of-tree entries. Compile the three detached CLIs and
a separate application importing the packaged codecs, under the C8 trace
and static artifact checks. Verify an independently decoded sync-flush
prefix before EOF and final output. For each format require stock decode,
fragmented candidate decode of stock bytes, and error 7 on one byte less
than the required output. No prebuilt Wasm or ELF belongs in this archive.

Repeat C52 pinned native-stock traffic unchanged on two logical CPUs per
profile with taskset. The figures below use CPUs 0–1 and 2–3 respectively,
one five-cohort series per profile on a shared Linux x86-64 machine.
Each pair is the current restored Goose route followed by native stock.
The prior codec is retained as a third rotating control per C52. This is
a measurement of this fixture, not a capacity guarantee.

| Profile | Mode | Clients | CPU ms/request | Wall p95 ms | Requests/s |
|---|---|---:|---:|---:|---:|
| -O0 | identity | 1 | 1.559 / 2.024 | 2.786 / 2.763 | 505.58 / 458.41 |
| -O0 | identity | 2 | 1.625 / 1.754 | 3.967 / 3.743 | 613.74 / 617.36 |
| -O0 | gzip | 1 | 11.516 / 8.962 | 16.136 / 11.788 | 75.22 / 101.60 |
| -O0 | gzip | 2 | 12.820 / 8.975 | 21.090 / 16.050 | 118.99 / 154.78 |
| -O2 | identity | 1 | 1.310 / 1.381 | 2.053 / 2.169 | 399.65 / 476.61 |
| -O2 | identity | 2 | 1.576 / 1.535 | 3.818 / 3.665 | 522.12 / 495.19 |
| -O2 | gzip | 1 | 9.597 / 8.589 | 12.448 / 10.587 | 91.59 / 95.53 |
| -O2 | gzip | 2 | 9.386 / 8.066 | 16.333 / 13.870 | 149.71 / 162.99 |

The gzip response occupied 262284 bytes for 262144 identity bytes across
eight application flushes. Both direct variants produced the C57 digest.
Native stock differs in the OS header byte, with SHA256
6d3674ebbbe497907d5e5e0866c58e0dd648154a3a802adf46a67134d3a7cf3a.
All replies passed the stock decoder. Each restored server served 782
requests and emitted 6240 guest parts without cancellation. At two
clients gzip throughput was 23.1% below stock in the edit profile and
8.1% below in the optimized profile. The p95 gap remains in both. No
notification or worker-count change accompanies these results.

## C59 — Greedy match rejection and dense alphabets

Use the C52 level-two input and flush schedule. First compare against
`9f9678eb81e9c57401e4726fcd1deb95fc0b4541` with
`tests/profile_gzip.py --before-filter`. This is a local direct-AOT
encoder profile. Use `integration/bench_gzip.py --before-filter --series`
with C47's three paths and native stock flag for the matched HTTP test.
Do not infer HTTP throughput from the isolated profile.

Every Deflate writer adds a fixed 262144-byte table. For each inserted
three-byte prefix, index by its low 18 bits and record position bits
8–15 with the high bit inverted. A valid match can be at most 32506
bytes back, spanning at most 127 buckets of 256 bytes. A later colliding
insertion within that interval also passes the test. Modular subtraction
preserves the interval through wrap and the existing 1 MiB rebases.
An older entry can cause an extra ordinary search. Skip chain traversal
only on a definite miss. Keep hash links, probe budgets, token order,
block decisions and wrapper semantics intact. Clear the table on reset.
The HTTP owner reuses its level-two, dictionary-free writer and clears
payload storage before accepting another stream.

For at least 96 active symbols with frequencies below 256, stable
counting sort replaces comparison sorting. Visit symbols in increasing
order to preserve every equal-frequency tie. Retain the general sort
for sparse alphabets and larger frequencies. Keep Huffman lengths,
RLE, coding decisions and block boundaries observable through the
original wire checks.

The stream suite adds exact frame digests from the previous checkout
for prefix collisions, ring wrap, the oldest match at bucket boundaries,
fragmented targets and dense alphabets across levels 1, 2, 3, 6 and 9.
Stock decoding must expose the expected plaintext at every flush. Run
the ordinary live, owner, DD, staged Pen exporter, stock reference and
detached package checks in both profiles. On the 32 MiB live gzip
stream, sampled process RSS peaked at 2556 KiB in fast and 4688 KiB in
release. These observations exclude the DD worker pool. Size deployments
for the additional fixed state per resident writer, including idle slots.

On the shared x86-64 runner, 65 paired trials after warmup measured
median encoder time of 5.652 → 2.910 ms in fast and 4.321 → 2.428 ms in
release on CPU 0. Match and token time fell from 4.513 to 2.342 ms and
3.650 to 1.936 ms respectively. Block time fell from 0.761 to 0.293 ms
and 0.404 to 0.249 ms. The candidate finished sooner in 64 and 63 pairs.
Require the same 17 output lengths and all gzip bytes on every trial.

### C59 matched HTTP evidence

[C59.tsv](C59.tsv) records four series per profile on the shared AMD
EPYC 9V74 host. `baseline` is the C58 restored code at 9f9678e with the
original df9b396 control and added p50 reporting. A, B and C use
`52e0bb6d186557bfcf2154f1c17a971ec4a5f43e` with the C58 code as the
rotating control. `restored` denotes the candidate for each series.
The stock binary, route, DD revision, CPU affinity, level and checks
are unchanged from C58. Within each profile, compare rows from the
same run. The two profiles ran on CPUs 0–1 and 2–3 respectively.
Other tasks shared the host, including a build on CPU 3 in B.
Run C followed the other local workflows on the shared machine.

Two-client release throughput exceeded native stock by 26.0% and 12.5%
in A and B. Release p95 improved by 2.386 ms in A and regressed by
1.412 ms in B. Run C recorded 164.029 versus 144.889 requests/s and
p95 of 15.155 versus 14.744 ms. All three two-client edit-profile runs
lost to stock on throughput and p95, though the new encoder improved
throughput over the previous code in each. Fast narrowly beat stock with
one client in C only. See the [README](README.md#streaming-gzip-against-native-stock-dd)
for each comparison. The chart uses the harmonic mean of equal-sized
series using rates reported to three decimals. The one-file DD-JS sizes
were also rechecked against stock Node.js in both builds. They did not
change. That timing includes process startup and pipes for Goose versus an
in-process reference. It does not isolate codec speed.

Both local direct workflow replays from clean archives passed their
default jobs, including the detached package and staged DD and Pen tests.
Separate paired tests exercised the private encoder owner and the measured
restored servers. The default workflow omits other private paired gates.
GitHub Actions reported that account billing prevented the hosted jobs
from starting. No deployment or production readiness follows from C59.

## C60 — Single-piece owner output and literal pairs

Keep the C59 memory budget, full history, level, block boundaries and
match depth. Visit two definite literals per inner loop when available.
The first updates every hash link, token and frequency before the second
probe. Stop at the first possible match or the original input or token
limit. A four- or eight-step unroll cost more in exploratory release
profiles. No reduced search or special case for the measured bytes
is permitted.

The serial DD owner can use its private result as the scratch buffer
for a single input of at most 32768 bytes. Apply push and the original
flush or finish exactly once. Discard output and drop the stream on a
codec or output-budget failure. Larger inputs use the same fixed-slice
writer and bounded steps. Callers must bound the input and output budget
before calling, use a distinct non-aliased result and ignore it on error.
The output budget is a delivery cap. During the call the result can hold
one full emission before the length check. The staged DD adapter retains
the 16 MiB admission limit and input + floor(input/8) + 1024 byte budget.
For 32 KiB this removes a 37888-byte prefill and the scratch-to-result
copy. It does not guarantee a corresponding RSS saving. Each initialized
Deflate writer still has the C59 256 KiB filter, up to 4 MiB across 16
initialized slots in two workers, in addition to the codec state and
queues. No new retained per-stream state or queue capacity.

Run the C59 tests and private owner gate. Compare both output interfaces
byte for byte across all four HTTP codecs, two passes, empty pieces, 1,
257, 32767, 32768, 32769 and 61441 bytes. Test short output on both sides
of the threshold, terminal state and slot reuse. Keep the independent
flush, frame, cancellation, saturation, stale result and decode checks.
Use `tests/profile_gzip.py --c59` and the C47 HTTP command with
`--native-stock "$NATIVE_STOCK" --series --c59` in both profiles.
Fetch commit `d411cd43dd67203d1082506ceb5a2e69d4bbfaf6` in the local
history first. The harness stages its own DD adapter as well as its
codec sources to preserve the original comparison.

### C60 results

Run from `578d707622995b8b4593ae70a1faaecf3dc60570`. Use C47's
digest-checked native DD `66bd5d60e745894054f29821fa8703803c3e8af39f1d7f07f248a19c0edfb619`
and fixture builder `38ab9ebcaff9c8696d4026b0a59167ed4518f2dcd498faa689808e5cb3a86179`,
C52 scheduling, the locked direct tools and pinned restored selector.
On this shared AMD EPYC 9V74, CPUs 0,1 ran fast and 2,3 ran release.
Background builds and other tests sometimes overlapped. Use both
profiles, repeating the series three times with the same CPU assignment.

```bash
export GOOSEW_DAEMON=0
for opt in -O0 -O2; do
  export GOOSE_OPT=$opt
  cpus=0,1
  if [ "$opt" = -O2 ]; then cpus=2,3; fi
  taskset -c "${cpus%,*}" python3 tests/profile_gzip.py --c59 || exit 1
  for run in A B C; do
    taskset -c "$cpus" python3 integration/bench_gzip.py ../goose-linux ../goose-sqlite \
      "$STOCK_DD" --native-stock "$NATIVE_STOCK" --series --c59 || exit 1
  done
done
```

[C60.tsv](C60.tsv) labels the candidate restored, the previous version
d411cd4 and independent stock DD stock. The prior arm stages its original
worker adapter. One-client release rates were 118.71, 121.16 and
104.38 requests/s respectively, combining equal counts as in C59. The
[README](README.md#streaming-gzip-against-native-stock-dd) shows all
two-client gzip trials. C60 lost to C59 on two-client release rate
in C. Aggregate two-client identity throughput also trailed stock at
566.70 vs 589.93 requests/s in release and 504.10 vs 508.92 in fast.
No single-client or identity results contribute to the two-client
gzip figures. Pressure and host scheduling affect these tails.

For the isolated direct encoder, compare the same 17 output lengths,
exact wire and stock-decodable prefixes on every run. The table shows
medians over 65 paired trials after five warmups. Values are ms per
response. Match includes token generation and excludes block writing.

| Build | Version | Total | Match | Block | Fill | CRC |
|---|---|---:|---:|---:|---:|---:|
| Fast | C59 | 2.538 | 2.009 | 0.252 | 0.010 | 0.224 |
| Fast | C60 | 3.112 | 2.584 | 0.259 | 0.010 | 0.229 |
| Release | C59 | 2.553 | 2.031 | 0.248 | 0.010 | 0.211 |
| Release | C60 | 2.412 | 1.888 | 0.250 | 0.010 | 0.223 |

The match loop won 48/65 release trials and 4/65 fast. The latter is
a regression. Do not extrapolate the release result to the fast build.
The standalone 32 MiB live gzip test peaked at 2552 KiB fast and 4688
KiB release. Those figures include the process and exclude the DD pool.
Both clean local workflow replays passed, plus the paired owner checks.
Private gates omitted by the default workflow remain separate.

## C61 — Shared chain probe trial, rejected

The C60 two-position loop called a helper for every definite literal
even though the fast build did not remove the calls. The trial kept
two positions in the loop and called one shared chain probe only on a
possible filter hit. Both positions still read the current head and bucket before
committing all links, tokens and counts in order. Never speculate past
a possible match. The probe preserves the exact search depth, distance
and fallback matcher. The admission, owner, scratch and filter bounds
remain those of C60.

Use the C60 commands with the same C59 control and the same two stock
executables. The extra stream test moves immediate repetition across
both parities of the lookahead, token and window boundaries. For greedy
levels 1, 2 and 3 require the digest of every piece including lengths
from both C60 profiles and stock decoding after each flush. The digest
includes empty responses. The complete 17-test stream suite, live test,
owner probe, detached application, staged DD and Pen components are
required in each direct profile.

The single-CPU isolated profile showed median match and token time of
2.049 vs C59's 2.151 ms in fast and 1.976 vs 2.222 ms in release.
C61 won 46/65 and 48/65 pairs respectively. Total time was 2.651 vs
2.752 ms and 2.525 vs 2.749 ms. Live gzip at 32 MiB peaked at 2560 and
4692 KiB in the two profiles. The worker model and per-writer 256 KiB
match filter are unchanged. The small difference in sampled RSS does not establish a change in
memory use.


The shipped code retains C60. To reproduce the rejected arm, take a
disposable checkout of `17f61fd097e6c1c238902fab2537e475a392a25e`,
apply [the isolated change](docs/experiments/C61.diff) with git apply,
then repeat the C60 commands above. Both profiles ran concurrently
on separate pairs of logical CPUs. Other local tests and builds overlapped,
including a Linux build and codec conformance checks. Keep [all six
series](C61.tsv) separate from C60. These runs directly compare against
C59 and native stock DD. The separate C60 series had different load.

Each cell shows trial / C59 / native stock DD. Each server returned 240
two-client gzip responses per row with the original wire checks.

| Build | Run | p50 (ms) | p95 (ms) | Requests/s |
|---|---|---:|---:|---:|
| `-O0` | A | 13.301 / 13.79 / 12.411 | 17.048 / 20.063 / 15.197 | 140.915 / 131.609 / 148.911 |
| `-O0` | B | 13.132 / 13.482 / 12.023 | 20.63 / 20.108 / 17.872 | 137.022 / 132.911 / 150.672 |
| `-O0` | C | 14.741 / 14.775 / 12.836 | 23.284 / 22.639 / 17.352 | 112.615 / 122.257 / 142.69 |
| `-O2` | A | 11.381 / 11.441 / 13.089 | 15.232 / 18.092 / 19.977 | 158.615 / 150.22 / 131.149 |
| `-O2` | B | 11.527 / 11.899 / 12.462 | 25.079 / 21.482 / 20.632 | 117.611 / 131.653 / 135.033 |
| `-O2` | C | 11.532 / 11.553 / 12.541 | 18.223 / 16.68 / 16.57 | 125.243 / 138.185 / 144.127 |

Release B and C lost to stock on both p95 and throughput. Fast missed stock
in all three two-client runs. Improvements in the isolated match loop
did not produce a repeatable end-to-end win, and duplicating the table
updates increases maintenance. Keep the extra parity fixture in the
regular suite. Both the trial and retained code passed all 17 stream
tests in both profiles.

## C62 — Fast compiler scope experiment

Preserve C60 as the ordinary codec source. In a disposable checkout
with local history at `578d707622995b8b4593ae70a1faaecf3dc60570`,
apply [the isolated change](docs/experiments/C62.diff) with git apply.
Use the C60 commands, replacing --c59 with --c60 in both programs.
The prior arm uses C60's exact library and worker adapter. Use the same
two stock executables, guest, level two, eight flushes, payload, CPU
pairs and three fresh series per profile. No change to scheduling,
probe limits, frame boundaries or completion semantics. The patch is
excluded from the package.

Run the stream, live, package, DD, staged Pen and owner checks in both
profiles. The new neighboring cases repeat blocks of 32505–32507 and
32767–32769 bytes, including split pushes, empty pushes, partially
compressible blocks and eight flushes. Require stock decoding at
each flush. The digest covers every segment length and byte in order
and was generated identically by both C60 builds. The trial and
ordinary builds passed all 18 stream tests in both profiles. The trial
also passed the paired owner checks and produced the same 262284 gzip
bytes as C60 for each measured HTTP response. Native stock differs
only in the OS byte. Only one baseline selector may be supplied.

### C62 results and compiler handoff

Reproduce at `9bc192d041fb5292865db0cfaeeec90657e0b04c`. In
[C62.tsv](C62.tsv), restored means the trial, 578d707 is the intact
C60 build and stock is native stock DD. The raw series contain both
identity and gzip, one and two clients, CPU and wall results, exact
lengths and hashes. The table shows two-client gzip **trial / C60 /
stock DD**, 240 responses per arm in each row. Shared EPYC 9V74, CPUs
0,1 for fast and 2,3 for release. Local builds and tests overlapped
some series. Treat the 0.001 request/s difference in fast B as a tie.

| Build | Run | p50 (ms) | p95 (ms) | Requests/s |
|---|---|---:|---:|---:|
| `-O0` | A | 13.048 / 14.987 / 11.87 | 15.925 / 20.351 / 15.577 | 145.289 / 123.591 / 156.491 |
| `-O0` | B | 13.5 / 15.396 / 12.16 | 18.886 / 22.523 / 17.289 | 132.88 / 122.965 / 132.879 |
| `-O0` | C | 10.645 / 12.173 / 10.597 | 15.111 / 16.979 / 14.495 | 163.172 / 139.714 / 159.642 |
| `-O2` | A | 10.8 / 10.729 / 11.631 | 15.124 / 13.542 / 15.708 | 162.168 / 172.726 / 153.544 |
| `-O2` | B | 10.626 / 10.725 / 11.668 | 13.867 / 13.503 / 15.32 | 173.38 / 174.901 / 158.924 |
| `-O2` | C | 11.597 / 11.674 / 12.274 | 15.191 / 16.69 / 17.468 | 155.911 / 155.668 / 133.576 |

The trial used a compiler-checked leaf for the 18-bit filter read.
The pinned [inliner](https://github.com/mewhhaha/goose-to-wasm/blob/v2026.6-2/selfhost/optimizer.goose#L1276-L1282)
normally refuses fast-mode inlining without a checked function. The
[program-level switch](https://github.com/mewhhaha/goose-to-wasm/blob/v2026.6-2/selfhost/optimizer.goose#L4431)
changes eligibility across the build. Bounds still require a compiler
proof. A rejection fails the build. The difference cannot be attributed
to this one table read alone.

The isolated profile on CPU 4 improved fast match and token work in
55 of 65 pairs (median 2.847 vs 3.290 ms) and total time in 54 (3.638
vs 3.917 ms). Release won only 29 and 31 pairs, at 2.032 vs 2.048 ms
and 2.580 vs 2.556 ms respectively. The 32 MiB live gzip process peaked
at 3916 KiB fast and 4616 KiB release. No stream state or budget changed.

| Direct DD build | Wasm bytes | ELF bytes | Traced cold build seconds A / B / C |
|---|---:|---:|---:|
| Fast C60 | 8568278 | 20281068 | 12.909 / 11.784 / 11.513 |
| Fast trial | 22742203 | 56095516 | 25.176 / 27.016 / 25.631 |
| Release C60 | 22908810 | 58927068 | 27.458 / 26.959 / 27.267 |
| Release trial | 21937132 | 56303484 | 27.718 / 30.261 / 27.824 |

Keep the ordinary source at C60. The trial improved fast two-client
throughput 13.8% but still trailed stock at p95 in every run. The fast
ELF grew 2.77 times and median cold build time more than doubled. Both
release arms beat stock on throughput and p95 in every run. Against C60
the trial lost twice on both measures. A durable fast-path change needs
a scoped inlining decision from goose-to-wasm, followed by the same
build-size, memory, exact-output and HTTP comparison. No compiler or
consumer changes are part of this trial.

Both clean local default workflow replays at 9bc192d passed, including
the ordinary package and staged DD and Pen components. The paired
owner and HTTP experiments ran separately. Default jobs do not qualify
all private gates. Hosted jobs remain subject to the account billing
block.

## C63 — Rejected history and filter experiments

Use C60 at 578d707622995b8b4593ae70a1faaecf3dc60570 and the pinned
B12 oracles. In a disposable checkout, apply [C63.diff](docs/experiments/C63.diff)
to the C62 sources (8cd74e801d18449d0210906113cacefdca30bb5d).
It stores a saturated 16-bit backwards distance in place of each
32-bit chain pointer. Distances beyond the 32,506-byte search window
are already unusable. This saves 65,536 bytes per writer but adds an
operation to every insertion. The retained writer still uses 32 bits.

Use this revision's integration/bench_gzip.py with the C60 instructions,
replacing --c59 with --c60 and using CPUs 0,1 in both profiles.
[C63.tsv](C63.tsv) includes all three fresh runs per profile. Over 720
two-client B12 responses, CPU ms/request for trial / C60 / native stock
were 14.001 / 12.623 / 9.976 fast and 8.575 / 8.098 / 9.371 release.
Aggregate rates fell from C60's 114.41 to 99.55 fast and from 156.66
to 151.89 release. This tradeoff did not justify adoption.

Separately, change the 262144-entry byte table and mask in C60's
deflate.goose to 2^k and 2^k-1, leaving the full chain unchanged.
Run tests/profile_gzip.py --c60 with each configuration. At 17, 16
and 15 bits, exact-wire median time over 65 trials rose to 3.868,
4.668 and 5.327 ms fast (controls 3.304, 3.137 and 3.132) and to
3.196, 4.005 and 4.893 ms release (2.595, 2.568 and 2.643).
Keep the 18-bit filter. These are isolated writer timings.

## C64 — Reuse idle DEFLATE writers

Route IDs rotate with each response. Indexing the DEFLATE vector by
route therefore initialized eight writers per owner even with only
one active stream. Assign each newly admitted gzip or zlib route the
lowest available writer. Grow only when all existing writers are live.
Release the index on completion, rejection or drop. Reinitialize before
reuse through the same HTTP reset. Never move a live stream to a different
index or share one writer between routes. The two owners and their
eight-route limits, compression settings and packet flow remain unchanged.

The mapping costs 64 bytes per owner. The backing vector's logical
length follows peak concurrent DEFLATE streams in that owner. Vector
capacity and allocator retention are separate. A single writer's size
and the worst case of 16 simultaneous writers remain unchanged. The
owner probe checks sparse rotation, interleaved gzip and zlib, failed
short writes, duplicate admissions, drops, reuse and all eight leases.
Brotli and Zstandard retain their original placement.

### C64 reproduction

Use full git history, C60 locked stock builds, sibling prerequisites
and the same native Scriptw DD fixture as C60. Keep the two CPUs fixed
within each comparison. Run both profiles concurrently for paired runs
or one at a time for serial runs. All arms in a given trial share the
same control backup and request bytes on this AMD EPYC 9V74 host.

```bash
export GOOSEW_DAEMON=0
for opt in -O0 -O2; do
  export GOOSE_OPT=$opt
  cpus=0,1
  if [ "$opt" = -O2 ]; then cpus=2,3; fi
  python3 tests/test_stream.py || exit 1
  python3 integration/test_owner.py ../goose-linux || exit 1
  taskset -c "$cpus" python3 integration/bench_gzip.py ../goose-linux ../goose-sqlite \
    "$STOCK_DD" --native-stock "$NATIVE_STOCK" --series --c60 --resources || exit 1
done
```

[C64.tsv](C64.tsv) uses restored for the candidate, 578d707 for the
C60 library and adapter, and stock for the native DD oracle. The stock
server SHA256 is 66bd5d60e745894054f29821fa8703803c3e8af39f1d7f07f248a19c0edfb619.
Each server handles 3,906 requests including warmups and sentinels.
A, B and C repeat the original seed 42 input on the same servers.
Short and other use Random(43).randbytes(32767) and
Random(44).randbytes(32768). Repeat the posted bytes eight times,
flush on each piece and finish. Check every identity and gzip response,
including a level-two stock zlib wire oracle and independent inflation.
The gzip OS byte is the only expected difference. No structural changes
to the output or relaxation of byte checks.

Each two-client row pools five groups of 48 checked responses in balanced
server order. Total CPU sums process-clock deltas over measured batches,
including four staged descendants or all stock threads. Maximum summed
VmHWM is a conservative lifetime high-water bound at cohort ends.
Shared pages count repeatedly and peaks may occur at different times.
Compare within one run. This cannot measure unique physical memory or
attribute an entire server's RSS to a single writer. The two client
clock measurements use the same end-of-response criterion as C60.

### C64 measured results

Direct builds at 9d2b57f used the pinned C60 consumer and reference
tools. The rate in the README is the harmonic mean of A, B and C,
which have equal counts. Each row below shows **C64 / C60 / native
stock DD**, two clients, 240 checked responses per server. See the
[raw rows](C64.tsv) for identity and one-client controls, CPU,
memory, executable size and body digests.

| Profile | Trial | p50 ms | p95 ms | Requests/s |
|---|---|---:|---:|---:|
| `-O0` | paired-A | 12.453 / 13.023 / 11.429 | 19.421 / 18.394 / 15.848 | 131.161 / 132.384 / 158.359 |
| `-O0` | paired-B | 14.985 / 14.992 / 12.435 | 19.465 / 21.02 / 17.325 | 125.048 / 112.656 / 143.025 |
| `-O0` | paired-C | 15.471 / 15.841 / 12.911 | 18.184 / 20.926 / 19.139 | 120.789 / 116.718 / 140.459 |
| `-O0` | paired-short | 15.667 / 15.152 / 12.212 | 20.424 / 19.636 / 15.081 | 120.891 / 121.405 / 154.341 |
| `-O0` | paired-other | 15.19 / 14.923 / 12.106 | 21.566 / 20.485 / 15.008 | 119.778 / 120.924 / 146.885 |
| `-O0` | serial-A | 12.673 / 13.075 / 11.426 | 16.95 / 18.743 / 14.283 | 142.859 / 128.368 / 165.309 |
| `-O0` | serial-B | 13.562 / 13.347 / 11.298 | 17.016 / 17.434 / 14.623 | 141.802 / 140.244 / 163.211 |
| `-O0` | serial-C | 14.875 / 14.894 / 12.255 | 19.872 / 18.617 / 19.422 | 117.525 / 126.191 / 147.337 |
| `-O0` | serial-short | 14.508 / 14.087 / 11.836 | 21.292 / 19.301 / 16.955 | 122.917 / 126.112 / 149.935 |
| `-O0` | serial-other | 15.167 / 14.826 / 11.731 | 18.691 / 18.972 / 14.98 | 127.678 / 120.384 / 154.478 |
| `-O2` | paired-A | 11.697 / 11.579 / 12.465 | 16.185 / 18.468 / 15.945 | 155.62 / 139.424 / 147.441 |
| `-O2` | paired-B | 11.816 / 11.857 / 12.647 | 20.966 / 17.264 / 19.059 | 144.197 / 149.207 / 135.877 |
| `-O2` | paired-C | 11.673 / 11.435 / 12.311 | 14.664 / 14.573 / 16.963 | 160.573 / 165.302 / 149.142 |
| `-O2` | paired-short | 12.054 / 11.933 / 12.67 | 16.796 / 16.346 / 15.897 | 151.813 / 133.79 / 125.207 |
| `-O2` | paired-other | 12.227 / 11.713 / 12.334 | 20.375 / 18.471 / 17.051 | 132.603 / 147.214 / 133.471 |
| `-O2` | serial-A | 12.083 / 11.761 / 12.92 | 17.125 / 16.232 / 18.535 | 145.476 / 151.929 / 138.414 |
| `-O2` | serial-B | 11.436 / 11.114 / 12.399 | 13.504 / 15.756 / 15.08 | 167.037 / 158.446 / 151.959 |
| `-O2` | serial-C | 11.837 / 11.998 / 12.656 | 16.593 / 17.273 / 15.291 | 150.359 / 152.771 / 148.29 |
| `-O2` | serial-short | 10.984 / 11.247 / 12.117 | 13.845 / 13.477 / 14.674 | 173.778 / 170.851 / 157.228 |
| `-O2` | serial-other | 11.07 / 11.291 / 12.138 | 13.339 / 13.301 / 13.863 | 173.232 / 171.078 / 158.458 |

### C64 decision

Keep the dense mapping for its memory reduction. Both profiles' CPU
totals stayed within 1.6% of C60 over each A–C group. The serial fast
group cost more CPU. Release was 10–12% below stock CPU per response.
Its p95 beat stock in three of six original trials and two of four
neighboring trials. On neighbors it won throughput in three of four.
Fast still trails stock on rate for every two-client gzip case. C60's
earlier three p95 wins remain a separate measurement. Shared scheduling
and differing run orders preclude a general latency guarantee.

The complete DD ELF stayed at 20,281,068 bytes fast or 58,927,068
release for both Goose arms. Stock was 30,314,408 bytes. The paired
Wasm grew from 8,568,278 to 8,568,851 fast and from 22,908,810 to
22,909,376 release. Identity bodies were 262,144 bytes, or 262,136
for short. Gzip bodies were 262,284 and 262,276 respectively. Both
Goose branches matched exactly for every measured response. Full
content equality and all eight flush boundaries remain release gates.

Local clean archives of 9d2b57f passed 51 tests per profile in the
default workflow with installed pinned prerequisites. Separate local
owner probes and the measured private server runs passed. Private
sibling jobs marked skipped by the default workflow remain separate.
GitHub Actions reported billing prevented job startup. No hosted pass,
general production qualification or approval of consumer changes follows.

## C65 — Process-tree memory attribution

The C64 lifetime VmHWM column deliberately counts the same pages in
multiple processes. For current consumption use [C65.tsv](C65.tsv).
It sums proportional set size (PSS) over the actual server tree at each
scheduled observation. It never sums peaks from different observations.
Linux private bytes are 1024 × (Private_Clean + Private_Dirty) in KiB.
They exclude pages shared only among members of that same tree. This
matters for forked code, inherited heap and queues.

### C65 reproduction

Use C64 source 9d2b57f1edab71b953d232189c358918b91618e7, the C60 stock
builds and tool locks, and this revision's integration scripts. The
staged Linux pin is 5e710baf615d9a952e5b0ee79dc5b69b424b8e49, DD is
ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae. Require readable Linux
smaps and smaps_rollup for the launched processes. Run one profile
at a time on the same host as C64. Use absolute paths for stock DD.
All candidate builds use the audited goosew to wtime-aot path.

```bash
export GOOSEW_DAEMON=0
out=$(mktemp -d)
for i in 0 2; do
  export GOOSE_OPT=-O$i
  taskset -c "$i,$((i+1))" python3 -Bu integration/bench_memory.py \
    ../goose-linux ../goose-sqlite "$STOCK_DD" "$NATIVE_STOCK" >"$out/dd$i" || exit 1
  taskset -c 4 python3 -Bu integration/memory_owner.py >"$out/owner$i" || exit 1
done
python3 integration/memory_table.py "$out/dd0" "$out/dd2" >"$out/trees.tsv"
grep '^slots ' "$out"/owner*
```

Per profile both servers restore the same stock control backup. Fresh
deployments have new database identities. These are the measured SHA256s.

| Profile | Control backup | Static server ELF |
|---|---|---|
| Fast | e7f592f481b31f824e990741dbb2abe36c9001cbff7ad783f70695200d06f7ab | 889ae5d6a2376022e45ba790357ac149c6c94e1b4468d6a98457a0b4a1e69851 |
| Release | ff2500e58ac194d3650de9ef9bc2cc1fb7ce0c7172dbb100d691bd07454c34b3 | c40c8afe6a6114f817b4b5449fb090b86a42d2819b3772d5d2a02f172df7f305 |

Measure readiness before the first public request, the first sentinel,
then 130 pairs of identity responses followed by 130 pairs of gzip
responses. Two clients use the same posted 32,768 bytes, 8 pulls, level
two and flush schedule as C64. Each pair alternates which server goes
first. Every response is checked byte for byte, including the stock
gzip OS byte difference and independent decompression. Each staged
server reported 522 served, 520 started, 4,160 emitted and zero cancelled.

The observation gate holds both clients after one body byte on batches
1, 2, 8, 14, 20 and 26 of each 26-pair cohort. The server may finish
into the kernel before the read completes. Samples align on client
progress, not wall-clock instants or exact internal allocation events.
Record drained observations after the first pair and each phase too.
Scans are sequential within a tree and each duration is in the TSV.
The largest observed value can miss a shorter peak. The gate perturbs
timing, so only the separate C64 benchmark is suitable for latency.
The stock launcher uses one process with 2 threads ready, 3 after the
sentinel and 5 during gzip. C64 uses a loop, two encoder owners and two
guest workers, all single-threaded. Check fork order against the staged
entry and require only guest children to consume material CPU during
identity. Both owner processes must become active under gzip.

### C65 attribution

All values below are KiB. Private and PSS peaks are independently
selected from the 30 gzip observations for each arm. The peak values
coincided within each arm. The raw table also records exact private bytes.

| Profile | Server | Ready PSS | Gzip peak | Growth | Ready private | Peak private | Growth |
|---|---|---:|---:|---:|---:|---:|---:|
| Fast | C64 | 113142 | 161576 | 48434 | 18036 | 49700 | 31664 |
| Fast | Stock | 134111 | 146601 | 12490 | 133420 | 145880 | 12460 |
| Release | C64 | 141962 | 191133 | 49171 | 46776 | 75272 | 28496 |
| Release | Stock | 134255 | 146709 | 12454 | 133564 | 145988 | 12424 |

At the release PSS peak, raw RSS summed to 601224 KiB across C64's
five processes versus 148148 KiB for stock. PSS reduced this apparent
442.5 MiB difference to 43.38 MiB. Stock still used less total memory.
Private bytes alone would reverse that conclusion.

Use the drained gzip snapshot for mapping attribution. These rollup
categories partition PSS up to kernel rounding. Executable columns
are subsets measured separately from smaps, with per-mapping rounding.

| Profile | Server | PSS | Anonymous | File | Shared memory | File executable | Other executable |
|---|---|---:|---:|---:|---:|---:|---:|
| Fast | C64 | 161560 | 131026 | 18265 | 12266 | 16677 | 5710 |
| Fast | Stock | 146161 | 113680 | 28557 | 3924 | 21232 | 5712 |
| Release | C64 | 191109 | 129746 | 49094 | 12265 | 47481 | 5710 |
| Release | Stock | 146579 | 113972 | 28471 | 4136 | 21431 | 5712 |

Release carries 26050 KiB more executable file pages. Stock has more
non-executable file pages, reducing the net file difference to 20623.
The remaining gap is 15774 anonymous and 8129 shared KiB plus rounding.
Fast has fewer executable file pages than stock. Both builds retain
similar anonymous and shared working sets. Runtime and heap share the
anonymous category. Code mappings cannot identify hot functions.

From ready to identity drain, release guest workers added 24538 KiB
anonymous PSS while both owners combined added 18. From identity to
gzip drain the two owners added 9688 KiB anonymous PSS and the guests
added 4. Shared PSS rose 6996 KiB in that second phase. The pinned
scheduler uses a sparse shared ring and dequeue area. Pages become
resident on use. Identity first and gzip second include queue warmup,
so the entire increase cannot be assigned to the codec.

[Standalone owner measurements](C65-owner.tsv) keep up to eight real
streams open between acknowledged steps. Step 0 is the loaded input,
steps 1, 10, …, 64 admit a writer, and each next eight steps check a
32 KiB sync flush. Steps 73–80 check trailers. Every gzip stream must
match the same C64 wire oracle including flush visibility. The first
admission added 2700 KiB anonymous PSS fast and 4032 release, while
each later admission added about 675 KiB. The large arrays account for
672 KiB per writer before scalar metadata and frequency tables. The
first admission includes temporary and runtime pages. Eight live writers
and their output scratch reached 7652 and 9004 KiB respectively and
remained resident after finish. These isolated numbers cannot be
subtracted directly from full server PSS.

Pairing *by batch* instead of subtracting independently observed maxima,
the median C64 minus stock gzip PSS gap was 15,241 KiB fast and 44,552
KiB release. The gap was positive at all 30 boundaries per profile.
The release C64 peak scan took 98.1 ms, far longer than its 9.4 ms
median. The median C64 PSS was within 8 KiB of that peak. Keep these
comparisons separate from the C64 latency samples and the Linux VM
snapshot experiment.

The immediate task is to isolate first-admission temporaries. Longer
term, evaluate writable storage directly in the owner and live-page
cost per concurrent stream under the same queue and reset rules.
Require a matched CPU and memory improvement without sacrificing
release throughput, p95, format or ownership before adopting a change.

## C66 — Rejected writer initialization trial

Keep C64 on the package path. The [isolated patch](docs/experiments/C66.diff)
moves the same initial field values onto the struct and constructs an
owner slot directly before configuring level two. It removes the nested
full-writer return from this path. This tests an allocation hypothesis.
It is excluded from the package and has no effect on the served codec.
It also leaves a different internal level field on invalid constructor
arguments. Both branches reject those arguments. Avoid carrying that
difference or a second set of initialization rules into a future design.

For reproduction apply the patch with git apply in a disposable checkout
of 052a52e92b7e2ec26b88c995c1f91f3749472ce5. Use the same dependencies,
commands and assertions as C65. Run integration/memory_owner.py --compare
on CPU 4. For latency use the C64 reproduction unchanged, with the
two profiles concurrent on disjoint CPU pairs, followed by release on
its own. Only in this experiment the patch redirects the --c60 selector
to the exact C64 implementation 9d2b57f1edab71b953d232189c358918b91618e7.
Check that 9d2b57f is the printed prior arm. For the memory table
rename the instrument's C64 arm to trial. The trial passed both direct
profiles' 18 stream tests and the owner probe. The stock DD and zlib
wire checks use the same eight flushes as C64.

* [First admission CPU](C66-owner.tsv) uses 31 pairs of fresh processes
  per profile, alternating order. Time the process CPU interval from
  acknowledging the loaded input through the first writer's reply.
  This includes the marker I/O. Median fast fell from 1.214 to 0.864 ms
  (30/31 wins), release from 1.958 to 1.058 ms (29/31). First admission
  increased anonymous PSS by 2024 KiB in both trial profiles.
* [Process-tree samples](C66-memory.tsv) repeated C65 in new paired
  launches. Trial gzip peaks of 156190 KiB fast and 187140 release
  were 5386 and 3993 KiB below the respective C65 runs. The two owners'
  combined private memory after gzip drain fell from 14352 to 8952 KiB
  fast and 12936 to 8952 release. These observations identify an
  initialization cost beyond the persistent live arrays, without
  claiming every anonymous page is a writer.
* [Matched traffic](C66.tsv) uses the C64 columns. Restored is the trial.
  ELF size held at 20281068 bytes fast and fell 8192 bytes in release.
  Each aggregate below covers 720 checked two-client gzip responses per
  arm, with equal counts across A, B and C. Entries are **trial / C64 /
  native stock DD**. Inspect the TSV for each latency distribution
  and the identity and neighboring controls.

| Profile | Run | CPU ms/response | Requests/s |
|---|---|---:|---:|
| Fast | Paired | 12.137 / 11.426 / 9.415 | 112.59 / 123.13 / 149.55 |
| Release | Paired | 8.463 / 8.209 / 9.219 | 160.10 / 167.79 / 156.16 |
| Release | Serial | 7.219 / 7.363 / 8.735 | 189.68 / 190.44 / 169.37 |

The paired release trial used 3.1% more CPU per request than C64
and lost throughput. The serial CPU ordering reversed, but the
serial rate also trailed C64. Trial p95 improved over C64 in four
of six release rounds. In paired B it rose from 13.433 to 15.530 ms
and in serial B from 12.381 to 12.572 ms. These are shared-host
observations. They do not prove a causal throughput regression or a
repeatable overall gain. Retain the C64 owner and exact writer.

The smallest next dependency for the writer is a direct-backend
construction probe that exposes how many full Deflate values are
materialized during append, with a way to initialize the destination
once under the existing reset contract. Merely marking constructors
inline or replacing push with resize plus fill gave the same first
admission footprint. Growing without a fill value traps. Keep this
separate from the larger file-backed release cost. A per-function
mapping of AOT text to resident executable pages would identify what
to address there. No compiler, Linux, DD or deployment changes here.

## C67 — Can the DD standalone linker replay C65?

**Yes, with one restored binding.** DD's unmodified staged linker still
rejects the C65 module at the private embedding ABI in both profiles.
[C67.diff](docs/experiments/C67.diff) adds the missing line to its pinned
wtime tree. The same C65 modules then link and serve the full workload.
In release the DD-linked server peaks 10,160 to 10,170 KiB lower in PSS
under gzip. The runs show no consistent throughput or p95 difference.
See [the comparison](#c67-comparison). Changing only the bootstrap
reproduced the entire C65 static ELF byte for byte. C65's own
measurements stand.

[C67.tsv](C67.tsv) records local Linux x86-64 artifact SHA256s, file
sizes in bytes and exit status for each link. A dash means no output.
The driver column identifies the source used with each build's staging
and private bindings. The two server inputs have different purposes.

* C65 uses the exact retained memory64 modules from [the tree
  measurements](#c65-reproduction), with the staged trusted driver
  based on wtime `b7bbde582cb0343fb404662cf60cf46708744858`.
* [DD 6652f2e](https://github.com/mewhhaha/dd/blob/6652f2e236363ac3b115a9969179ca7e2efc3479/docs/development.md#standalone-goose-server)
  uses a separate server module and a driver based on wtime
  `97083c2f4c32afbf850ee963f9d2c0185f1ca803`. Its provider pins are
  Linux `dc6550a698bcf52bcbe18fa915463c539918f0ce`,
  codecs `96d14e9efafcd549f9ce891a99549c5d84675550`,
  SQLite `603c14114abf615f1bafcb4ff0bd4a524aecfe04` and
  HTTPS `4a453fc1162b1721cc5c22c2e1833b8b34b4a19a`.

On a disposable checkout with those providers, run
`./build.sh test-goose-server`, save both outputs, then run
`GOOSE_OPT=-O0 ./build.sh test-goose-server`. Both passed the standard
loopback suite locally, including gzip, WebCrypto, KV, Memory, HTTPS,
restart, rollback, cache recovery and SQLite integrity. The trace
showed goosew v2026.6-2 direct Wasm, memory64, wtime-aot v0.17.0
building the trusted linker and that linker building the server.
Both server ELFs had three LOAD segments, no interpreter and no
dynamic section (`readelf -lW` and `readelf -dW`). Build tools still
use glibc. DD's standard hosted CI omits this opt-in target.

### Replay the two stages separately

Keep input modules and trusted tools in private scratch storage only.
For each profile retain DD's temporary `result/linker` and
`result/linker.wasm` during the link. The fast linker here came from
a second `server-goose` build whose outputs matched the test build.
For C65, retain the temporary driver Wasm or regenerate it in the
same staged tree with the `w.build_goose` call in
[Linux native_build.py](https://github.com/mewhhaha/goose-linux/blob/5e710baf615d9a952e5b0ee79dc5b69b424b8e49/integration/native_build.py#L146).
Check the hashes in the table before replay. Use absolute paths to
the pinned Linux x64 bootstraps and captured files. The bootstrap
executable SHA256s were `e246332fec716c94f7ef195bd2154620c626a3710e57709d0ec57c4d05f4303f`
(v0.14.0) and `ca0c21b0754b2de49cd01b4423ebc47478d0ad17cc617b1ada543191438a74e6`
(v0.17.0).

```sh
set -eu
cd "$(mktemp -d)"
cp "$C65_WASM" native.wasm
cp "$DD_WASM" worker.wasm
"$BOOT14" "$C65_DRIVER_WASM" --backend x64 -o old14
"$BOOT17" "$C65_DRIVER_WASM" --backend x64 -o old17
chmod 700 old14 old17
for tool in old14 old17; do
  "./$tool" --allow-files . -- native.wasm "$tool.elf"
  cmp "$tool.elf" "$C65_ELF"
done
"$DD_LINKER" --allow-files . -- worker.wasm worker.elf
cmp worker.elf "$DD_ELF"
rc=0
"$DD_LINKER" --allow-files . -- native.wasm cross.elf >log 2>&1 || rc=$?
test "$rc" = 1
grep -Fx 'unrecognized private C import: wt_c_describe' log
test ! -e cross.elf
```

The bootstrap change shrank the C65 **linker** from 6,369,496 to
5,918,890 bytes in release and 4,077,496 to 3,600,506 in fast.
The output remained 58,927,068 and 20,281,068 bytes respectively.
Both drivers pass `cdylib=false` to `compile_x64_with_linker`.
The v0.17.0 [compact shared-library layout](https://github.com/mewhhaha/wtime/blob/ff9b7ce939b029c04493d545e45afb56628b7979/src/aot/x64_codegen.goose#L3119-L3142)
returns before the standalone entry point.

Decoding the import and type sections found 24 distinct `env.wt_c_*`
signatures in C65 and the same set minus `wt_c_describe(i64,i64) -> ()`
in DD. The C65 x64 binding emits `store_describe`. DD's pinned binding
lacks that operation. wtime dropped the import and its binding between
the two pins. Its loader now declares `store_get_desc` instead.
`store_describe` itself is identical in both trees and still serves the
AOT runner, so C67.diff only restores the dispatch line. New modules
do not emit the import. Keep the patch in disposable trees. Neither wtime
nor DD needs it for a current build.

### C67 relink

Work in the disposable DD checkout above. Retain the composed `wt` tree
beside `result`. In a copy of that tree, with `$OPT` set to the profile,
`$GOOSEW` to v2026.6-2 and `$BOOT17` to the bootstrap above:

```sh
patch -p1 -i "$CODECS/docs/experiments/C67.diff"
GOOSEW_DAEMON=0 python3 - "$GOOSEW" "$OPT" <<'PY'
import sys
sys.path.insert(0, "scripts")
import build
build.build_goose(sys.argv[1], "src/c_api_link.goose",
    ["--target", "wasm-direct", "--wasm-memory64", "--wasm-max-pages", "4194304",
     "--cache-dir", "../relink-cache", sys.argv[2], "-o", "../patched.wasm"])
PY
cd ..
"$BOOT17" patched.wasm --backend x64 -o patched
chmod 700 patched
cp "$DD_WASM" worker.wasm
cp "$C65_WASM" native.wasm
./patched --allow-files . -- worker.wasm worker.elf
cmp worker.elf "$DD_ELF"
./patched --allow-files . -- native.wasm cross.elf
chmod 700 cross.elf
```

The `97083c2+C67.diff` rows in C67.tsv record the results. The patched
linker reproduces DD's own server byte for byte, so the added line changes
nothing for a module without the import. An unpatched rebuild in the same
tree still failed on `wt_c_describe`. On this host all four input modules,
all four driver modules, the C65 linkers and the four original server ELFs
matched their recorded SHA256s. The unpatched DD linker ELFs had the
recorded sizes but different digests (`c14ed3e9…` fast, `06767bc9…` release)
from the same driver Wasm and bootstrap. The cause was not investigated.

### C67 comparison

[linker_replay.py](integration/linker_replay.py) serves the same backup
from the original C65 ELF, the DD-linked ELF and native stock DD. It
reuses the C64 traffic and C65 memory instruments with their wire checks.
`$BUILD` is the retained C65 build directory holding `linux` and `native`.

```sh
for mode in traffic c65link restored; do
  GOOSEW_DAEMON=0 GOOSE_OPT=$OPT taskset -c 0,1 python3 -B integration/linker_replay.py \
    "$mode" "$BUILD" "$CROSS_ELF" "$STOCK_DD" "$NATIVE_STOCK" || exit 1
done
```

Local run of 2026-12-23 on a four-CPU Intel Xeon at 2.30 GHz, CPUs 0,1,
one profile at a time with nothing else scheduled. **The stock servers
here are not the pinned Debian builds.** Debian's archive was unreachable,
so both were built from the same DD archive with GCC 14.2.0 on Ubuntu 24.04
and its shared SQLite 3.45.1. Their SHA256s are `776bfab1…` (control) and
`34ff28ac…` (native). Compare columns within these tables, not with C64
or C65 timings.

[Traffic](C67-traffic.tsv) pools three trials per profile. Each entry is
**DD-linked / C65-linked / stock** for two clients and 720 checked
responses per server. CPU and p95 are ranges over trials.

| Profile | Coding | Requests/s | Median CPU ms | p95 ms |
|---|---|---:|---:|---:|
| Fast | gzip | 127.31 / 129.86 / 160.09 | 10.1–11.2 / 10.5–11.4 / 7.8–8.4 | 17.6–18.9 / 17.9–19.2 / 13.8–14.7 |
| Fast | identity | 648.62 / 648.13 / 704.47 | 1.43–1.52 / 1.42–1.62 / 1.34–1.66 | 3.41–3.46 / 3.40–3.46 / 3.24–3.30 |
| Release | gzip | 168.09 / 165.82 / 160.70 | 7.4–9.2 / 7.8–8.9 / 8.0–9.0 | 13.4–14.3 / 13.6–15.2 / 13.8–14.9 |
| Release | identity | 626.80 / 625.28 / 688.29 | 1.43–1.70 / 1.49–1.68 / 1.42–1.68 | 3.33–4.17 / 3.36–3.98 / 3.11–3.79 |

Every gzip response was 262,284 bytes. Both linked servers returned
the same bytes, and stock differed only in the gzip OS byte.

[Memory](C67-memory.tsv) uses two launches per linker, in opposite order.
Values are KiB from the first run. The second was within 60 KiB for
both linked servers and within 1,100 for stock.

| Profile | Linker | ELF bytes | Ready PSS | Gzip peak PSS | Drained file executable PSS |
|---|---|---:|---:|---:|---:|
| Fast | C65 | 20281068 | 113606 | 162213 | 16677 |
| Fast | DD | 19429340 | 108306 | 157518 | 12006 |
| Release | C65 | 58927068 | 142394 | 191753 | 47481 |
| Release | DD | 55224524 | 133196 | 181593 | 37339 |

The saving is file-backed executable memory: 4,671 KiB fast and 10,142
release. Anonymous and shared PSS moved by less than 40 KiB. Gzip peak
private memory did not fall and rose by 1,768 KiB in fast. The release
gap to this stock server narrows from about 40.8 to 30.5 MiB of gzip peak
PSS. The C65 anonymous and shared gap is untouched.

The two linkers differ by a whole wtime revision and DD's staged edits.
This does not identify which code generation change saved the pages.
Moving the restored server's build to the newer wtime pin is the way to
adopt the saving, and it would regenerate the module as well. Run the
full restored gates on that build. This replay covers only the stream
workload.

## C68 — Runtime comparisons

[Criteria, trial and reproduction](PERFORMANCE.md) separate the [stream matrix](C68.tsv) from the [restored DD workload](C68-DD.tsv). The decoder trial is rejected.

## C69 — Fresh DEFLATE writers and warmed gzip owners

A fresh writer must match the C68 per-operation output and chunk lengths at
every level from -2 through 9, including default selection, across raw, zlib
and gzip. Invalid levels must still fail before any input is accepted.
Run tests/test_stream.py in both profiles. The native stock zlib comparison,
phase attribution, admission and restored DD tests in the repository's
[performance gate](PERFORMANCE.md#c69-direct-writer-construction) qualify
different costs. The C oracle is never a package or candidate dependency.

## C70 — Current main against C69

Commits 7204671 through e1e6653 changed every encoder and decoder and moved
the pins to goosew v2026.6-13 and wtime-aot v0.18.33. The [measured results](PERFORMANCE.md#c70-current-main-against-c69)
compare them with 13e8c89 built by its own pins (v2026.6-2 and v0.14.0).

| Contract | State at e1e6653 |
|---|---|
| Wire formats | Independent decoders accept every output in both profiles. C1–C8 tests pass. |
| DEFLATE, zlib and gzip bytes | Gzip bytes are identical to C69 on all five fixtures. Lengths of all three formats match on the DD script. |
| Brotli bytes | Changed at 7204671. An 8,192-entry hash table without chains replaces the 65,536-entry chained search. WBITS stays 16. |
| Zstandard bytes | Changed at 7204671 and again in later commits through e1e6653. Level 2 now uses the fast matcher, which C69 used only for level 1. Encoder history is 33 KiB, down from 128 KiB. The frame still declares a 128 KiB window. |
| Encoder state | Declared fields total about 420 KiB for DEFLATE, 128 KiB for Brotli and 100 KiB for Zstandard. |

The size changes are regressions under the [decision rule](PERFORMANCE.md#decision-rule),
which requires preserved output or a separate speed and size comparison.
Fast gzip also failed the rule's comparison at e1e6653. `-O0` builds now use
the sliced CRC-32, which [removes that loss](PERFORMANCE.md#c70-fix-for-fast-gzip).
The checksum value and wire bytes are unchanged.
The restored DD series was not run. It needs the two stock DD binaries and
a goose-linux history containing `5e710ba`, so C64 and C69 remain the last
server measurements. Do not apply C70 stream results to that server.

## C71 — Paired gates in CI

The sibling repositories are public, so `.github/workflows/paired.yml` runs
the gates that test.yml leaves out. It needs no credential or repository
variable. Each job checks out full sibling histories, and every script still
selects its own pinned revision.

Both stock DD servers build in the digest-pinned `buildpack-deps:trixie`
image. `integration/build_stock.sh control` and `native` reproduce the 38ab9ebc
and 66bd5d60 digests exactly. Both need static SQLite, so the script removes
the image's shared `libsqlite3.so` link. The build tolerates the image's newer
OpenSSL 3.5.10, since the result is byte-identical. Builds take about eight
minutes and are cached by script content.

`integration/paired.sh` runs one suite for the profile in GOOSE_OPT:

| Suite | Gates | Inputs |
|---|---|---|
| `linux` | C15, C24–C27, C29, C30, C34–C36, C48–C50 | GOOSE_LINUX, GOOSE_HTTPS, GOOSE_STOCK_DD |
| `restored` | C32, C33, C37–C45 | GOOSE_LINUX, GOOSE_SQLITE, GOOSE_STOCK_DD |
| `gzip` | C47, C52–C56 | the `restored` inputs and GOOSE_NATIVE_DD |

Timings print for reference. They have no pass threshold, and hosted runners
are too noisy to compare against the recorded series. The pre-L28 baseline in
C33 stays manual.

The transport gate now detaches standard input. Workers inherit it, and the
pinned check fails if a worker holds any socket, so a runner that supplies a
socket as standard input failed C26.
