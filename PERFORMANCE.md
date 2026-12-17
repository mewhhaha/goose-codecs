# Runtime performance gate

Beat the stock implementation on each supported workload while preserving the
format, bounded streaming, compression effort, output and consumer behavior.
Start with DD gzip and measured decoder costs. Long term, qualify all public
encoders and decoders separately and track the resident executable pages of the
real owner alongside CPU. Keep the fast build small.

## Decision rule

* Run both direct goosew → memory64 Wasm → wtime-aot profiles on the same
  machine. Use independent stock implementations as oracles only. No C objects
  in shipped code. Record prior and trial pins and repeat in rotating order.
* First require the conformance, error, bounds, cancellation, packaging and
  consumer gates in [SPEC](SPEC.md). Stream boundaries and the exact B12 body
  are binding. A different level, output size or flush schedule needs a
  separate speed/size comparison. No substituting a stored stream or delaying
  a flush. Compare decoders using exactly the same input bytes.
* Require higher throughput and lower p50 **and** p95 against stock across
  repeated runs of each claimed case. Require the same direction against the
  previous build to call a change an improvement. Ties, mixed results or
  missing arms fail the claim. Check CPU, executable size, memory, neighboring
  fixtures and the other profile for regressions before adoption.
* Keep fresh-stream, warmed server and startup costs separate. Sum process CPU
  over matched requests. Use synchronized PSS and private bytes from C65 for
  memory decisions. Summed high-water marks double-count shared pages.

## C68 isolated matrix

[All three trials](C68.tsv) used a shared AMD EPYC 9V74, CPU 4. Each observation
constructs one stream for 256 KiB. Fixtures are deterministic JSON lines,
zero and short-period runs, repeated text and seeded incompressible bytes.
Each encoder gets eight 32 KiB pushes, a sync flush after every push and
a final finish. Gzip uses level 2, Zstandard level 2 and stock Brotli quality
4 alongside Goose's fixed encoder. These **encoder** results are speed/size
observations only. Each **decoder** consumes the same stock wire in chunks
up to 32 KiB. Goose has a 32 KiB output buffer and explicit total budgets.

Stock uses the Python bindings to zlib 1.3.1, Brotli 1.2.0 and libzstd 1.5.7
(zstandard 0.25.0). Each interval includes setup and output accumulation.
The stock interpreter is resident and includes Python call costs. Each
Goose observation starts a separate process with the clock inside the
driver, excluding launch, stdin and stdout. This is not a native C loop
comparison. Three warmup rotations precede 30 measured observations per
arm. Report nearest-rank p95, median and plaintext MiB per total timed
second. Both Goose arms must return identical bytes and independent
decoders check every distinct output.

The prior is `efa669079c1d1f36acf21fbdf92ffa7645c2b466`. The [trial](docs/experiments/C68.diff)
copies a period of DEFLATE history then doubles the initialized span in
both decoding loops. The one change passed all seven decoder tests in both
profiles. Keep the prior. Median release JSON-lines gzip p50 across three
runs fell from 0.879 to 0.814 ms, but median p95 rose from 1.017 to
1.071 ms. Fast p50 rose from 0.759 to 0.802 ms. Stock p50 was 0.274 ms
release and 0.212 ms fast. Investigate checksum and buffer costs separately
before another copy-loop change. No encoder or decoder change shipped.

Reproduce in a disposable checkout with full history and the pinned
[Python requirements](tests/requirements.txt). The before arm comes from
git. Without the trial patch this measures current sources against C67.

```bash
set -eu
export GOOSEW_DAEMON=0
git apply docs/experiments/C68.diff
for run in 1 2 3; do
  taskset -c 4 python3 -B tests/stream_cost.py >"matrix$run.tsv"
done
for opt in -O0 -O2; do
  GOOSE_OPT=$opt python3 -B tests/test_decode.py
done
```

## C68 end-to-end control

[DD results](C68-DD.tsv) are independent of the decoder experiment. Compare
the unchanged C64 owner (`restored`), C60 (`578d707`) and native stock DD
through the same restored B12 workload. No decoding inside the server.
The level-2 gzip response contains eight flushed copies of the same
32,768-byte block. All bodies are 262,284 bytes. Both Goose versions match
exactly. Stock differs only at the gzip OS byte. Every sample checks bytes
and decoding. Five rotating cohorts include 120 one-client or 240 two-client
responses per arm, mode and profile after warmup. CPU is cumulative process
tree time. This is one fresh series on CPUs 0,1. See C64 for earlier trials.

| Two clients | Arm | Requests/s | p50 ms | p95 ms | CPU ms/request |
|---|---|---:|---:|---:|---:|
| Fast | Stock | 140.773 | 12.500 | 18.483 | 9.94 |
| Fast | C60 | 116.919 | 15.505 | 19.430 | 12.62 |
| Fast | Current | 113.955 | 15.860 | 21.873 | 12.65 |
| Release | Stock | 143.014 | 12.421 | 16.259 | 9.87 |
| Release | C60 | 161.391 | 11.305 | 15.617 | 8.64 |
| Release | Current | 159.565 | 11.394 | 14.186 | 8.78 |

Release led stock on this gzip series. C60 led current on throughput.
Stock led fast gzip and two-client release identity throughput. Do not
generalize this to an isolated compression win or a stable tail advantage.
Use the C64 stock setup, DD `ca6dff2`, Linux `5e710ba`, control generator
SHA-256 `38ab9ebcaff9c8696d4026b0a59167ed4518f2dcd498faa689808e5cb3a86179`
and native DD `66bd5d60e745894054f29821fa8703803c3e8af39f1d7f07f248a19c0edfb619`.
Both profiles use the same direct tools pinned in build.sh for isolated tests
and the existing audited native DD linker for the server.

```bash
set -eu
export GOOSEW_DAEMON=0
for opt in -O2 -O0; do
  GOOSE_OPT=$opt taskset -c 0,1 python3 -B integration/bench_gzip.py \
    ../goose-linux ../goose-sqlite "$STOCK_DD" --native-stock "$NATIVE_STOCK" --series --c60
done
```
