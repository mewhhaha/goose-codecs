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

## C69 Direct writer construction

Build the configured DEFLATE writer in its return slot. C68 constructed a
large local writer, changed its level and returned the whole value. This
change eliminates a temporary on the fast path. The history, match effort,
reset behavior, output bounds and CRC are unchanged. The C68 transcript
test covers chunk lengths and bytes for all 36 wrapper/level combinations.
The baseline is `30e0d32152cc54f164e141736191dd3e9f578312`.

### Attribution and owner cost

[Phase clocks](C69-phases.tsv) pointed to fresh setup. In the first C68
fast JSONL run it took 763 of 1,712 µs. For release random data matching
took 3,786 of 5,634 µs encoding. Decoding that stock wire took 407 µs,
including 207 for CRC, 14 for inflate and 58 to append output. These are
medians of 21 observations after three warmups. Nested block time is
excluded from match time. Setup includes selection and construction.
The residual includes framing and driver work. Medians need not sum.
The phase build changes code layout and the setup clock itself did
**not** show a repeatable improvement. Trial 1 used CPUs 3 and 4 across
arms, trial 2 used CPU 4. Use uninstrumented rotations for comparisons.

[First writer admission](C69-owner.tsv) isolates the owner. Its control
`9d2b57f1edab71b953d232189c358918b91618e7` has the same src/codecs as C68.
Across 31 alternating trials fast process CPU p50/p95 fell from
1.393/2.009 to 1.123/1.764 ms. Release median was flat at 1.933 versus
1.931 ms. In trial zero fast private memory at one and eight admissions
fell from 3,192 and 7,964 KiB to 2,516 and 7,288 KiB. This saves 676 KiB
once across the process. Release PSS changed from 4,588 to 4,608 KiB
at one and 9,436 to 9,392 at eight. No release memory win established.

### Fresh streams against native zlib

[Four trials](C69-native.tsv) on the shared EPYC 9V74, CPU 4. Gzip level
2, eight 32 KiB pushes with a sync flush each, then finish. Same C68
fixtures plus DD B12. Each arm ran 45 times per operation in rotating
order after three warmups. Every Goose wire matched C68. All decoders
consumed the same stock wire and produced identical plaintext. Both
zlib headers and runtime are checked at 1.3.1. The test-only C executable
uses a fixed output area and calls end inside the clock. Goose grows
owned output and copies from a 32 KiB decode buffer. Inner times include
stream construction and output work. Outer process times include driver,
launch and pipes. CPU is cumulative child user plus system over 45 runs.

Fast encode medians across trial summaries, in **p50 / p95 ms · MiB/s**
of plaintext. Wire lengths are stock / Goose bytes. Treat unlike output
as a speed/size comparison. B12 differs from stock only at gzip OS byte 9.

| Fixture | Wire | Native zlib | C68 | C69 |
|---|---|---|---|---|
| JSONL | 10342 / 10347 | 0.539 / 0.824 · 409 | 1.847 / 2.950 · 107 | 1.622 / 2.345 · 140 |
| Runs | 1420 / 1418 | 0.425 / 0.654 · 531 | 1.549 / 2.259 · 143 | 1.268 / 1.960 · 177 |
| Text | 1653 / 1640 | 0.496 / 0.696 · 467 | 1.826 / 2.307 · 133 | 1.592 / 2.004 · 160 |
| Random | 262284 / 262284 | 5.643 / 7.073 · 42 | 6.740 / 9.754 · 32 | 6.355 / 8.093 · 38 |
| B12 | 262284 / 262284 | 5.127 / 9.422 · 43 | 4.181 / 7.502 · 52 | 3.932 / 6.220 · 55 |

All 20 fast encode comparisons improved on C68 in all three metrics.
Fast JSONL process CPU per stream fell from 2.953 to 2.333 ms, with
stock at 1.553. The direct benchmark ELF shrank by 160 bytes fast and
704 release. Release fresh results were mixed. JSONL p50 went from
2.765 to 2.812 ms and B12 p95 from 6.346 to 6.644 ms. The decoder did
not change. Retain this change for fast setup, with no general claim
against standalone zlib. Release matching and decoder CRC remain targets.

### Warm restored DD

[Both series with identity and serial controls](C69-DD.tsv) use the
same independently built stock binaries, hashes, DD and Linux inputs
as C68 above. Each row below covers 240 two-client gzip replies in five
rotating cohorts on CPUs 2,3. Same B12 byte checks. Cells show
**p50 / p95 ms · requests/s · CPU ms/request**.

| Trial | Stock DD | C68 | C69 (restored) |
|---|---|---|---|
| Fast A | 12.165 / 16.039 · 146.094 · 9.53 | 15.835 / 26.975 · 108.611 · 11.79 | 15.632 / 26.853 · 110.202 · 11.60 |
| Fast B | 10.770 / 14.121 · 167.988 · 8.60 | 11.929 / 17.450 · 142.039 · 10.14 | 11.762 / 17.076 · 147.864 · 9.93 |
| Release A | 12.216 / 15.516 · 153.948 · 9.30 | 11.525 / 18.988 · 146.297 · 8.75 | 11.254 / 14.744 · 156.854 · 8.60 |
| Release B | 11.985 / 22.915 · 129.913 · 10.08 | 10.925 / 17.894 · 154.825 · 8.29 | 10.618 / 13.563 · 163.357 · 8.31 |

Release beat stock and C68 in throughput, p50 and p95 in both runs.
Stock still won fast. Warm owners reuse writers. The shared machine,
mixed release CPU versus C68 and variability between trials preclude
attributing the entire difference to setup. The DD ELF stayed at
20,281,068 bytes fast and grew from 58,927,068 to 58,931,164 release.
Summed tree high-water marks count shared pages more than once.

### Reproduce C69

Use C68's full histories, Python dependencies and stock paths, plus
zlib 1.3.1 development headers and a C compiler for the oracle only.

```bash
set -eu
export GOOSEW_DAEMON=0
for trial in 1 2 3 4; do
  taskset -c 4 python3 -B tests/gzip_native.py >"native-$trial.tsv"
done
for trial in a b; do
  taskset -c 4 python3 -B tests/gzip_phases.py --before >"prior-$trial.tsv"
  taskset -c 4 python3 -B tests/gzip_phases.py >"current-$trial.tsv"
  for opt in -O2 -O0; do
    export GOOSE_OPT=$opt
    taskset -c 2,3 python3 -B integration/bench_gzip.py \
      ../goose-linux ../goose-sqlite "$STOCK_DD" --native-stock "$NATIVE_STOCK" --series --c68
  done
done
for opt in -O0 -O2; do
  export GOOSE_OPT=$opt
  for t in audit test_stream test_decode test_package test_flush_decode live; do
    taskset -c 4 python3 -B "tests/$t.py"
  done
  taskset -c 4 python3 -B integration/test_owner.py ../goose-linux
  taskset -c 4 python3 -B integration/memory_owner.py --compare
done
```
