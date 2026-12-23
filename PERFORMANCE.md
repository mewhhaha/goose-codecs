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

## C70 Current main against C69

Commits 7204671 to e1e6653 rewrote the hot loops of every codec and moved
the compiler pins twice. This compares the result, e1e6653, with the commit
before them, `13e8c89a` (C69).

### Verdict

These results are for e1e6653. The fast gzip loss was fixed afterwards. See
[the fix](#c70-fix-for-fast-gzip).

* **Release (`-O2`): 29 of 30 cases beat C69** in p50, p95 and throughput in
  all three trials, warm and fresh. The exception is gzip encoding of
  random bytes, at 6.007 against 5.180 ms warm and level when fresh.
* **Fast (`-O0`): gzip regressed.** Brotli and Zstandard won all 20 cases.
  Gzip decoding lost all five warm cases in every trial, by 1.2 to 3
  times. Gzip encoding lost up to 1.4 times and won no case in all trials.
* **Output grew** for Brotli and Zstandard on real text. See [sizes](#c70-output-size).
* Against stock C, release won 17 of 30 warm cases and 9 of 30 fresh ones
  in all three trials. Fast won 7 and 6.

### C70 method

[revision_cost.py](tests/revision_cost.py) uses the driver, fixtures and
stock C program of [bench_native.py](tests/bench_native.py), with the C68
rotation: three warmup turns, then 30 observations per arm in rotating
order. Each stream is 256 KiB in eight 32 KiB pushes with a sync flush after
each. Decoders all read the same stock wire. Every output is decoded by stock
C and compared with the input. Fresh starts one process per stream. Warm
averages 12 streams in one process after three untimed ones. The clock
excludes process launch and pipes.

Each Goose revision is built by its own build.sh, so C69 uses goosew
v2026.6-2 and wtime-aot v0.14.0. A third Goose arm, `retooled` in
[the raw results](C70.tsv), builds C69 sources with the current pins. It
had a lower median than C69 in 48 of 120 cases and never for gzip encoding.
The large gains therefore come from the source changes, including loops
written for the new compiler to recognize.

Stock is zlib 1.3.1, Brotli 1.2.0 quality 4 and Zstandard 1.5.7 level 2,
built from release sources with GCC 13.3 and linked statically. The host was
a shared 4-vCPU Intel Xeon at 2.10 GHz running Linux 6.18. The two profiles
ran at the same time on CPUs 1 and 3. This is a different CPU from C68
and C69, so compare arms within a table and not times across sections.
The B12-like fixture is the one in bench_native.py. It is compressible,
unlike the DD B12 body.

### C70 results

Cells are median p50 across three trials in milliseconds, as
**stock C / C69 / current**. The raw file also has p95 and throughput.

Release, warm process:

| Codec | JSON lines | Runs | Text | Random | B12-like |
|---|---:|---:|---:|---:|---:|
| gzip encode | 0.524 / 1.204 / 0.418 | 0.435 / 0.974 / 0.324 | 0.426 / 0.976 / 0.300 | 5.569 / 5.180 / 6.007 | 0.818 / 1.483 / 0.636 |
| gzip decode | 0.173 / 0.554 / 0.172 | 0.096 / 0.337 / 0.072 | 0.090 / 0.327 / 0.071 | 0.074 / 0.277 / 0.036 | 0.167 / 0.623 / 0.171 |
| Brotli encode | 0.815 / 2.369 / 0.530 | 0.348 / 1.711 / 0.089 | 0.145 / 1.563 / 0.089 | 0.383 / 12.869 / 0.057 | 0.648 / 2.136 / 0.128 |
| Brotli decode | 0.098 / 3.247 / 0.233 | 0.194 / 2.478 / 0.041 | 0.197 / 2.634 / 0.048 | 0.014 / 3.849 / 0.017 | 0.271 / 3.564 / 0.109 |
| Zstandard encode | 0.191 / 2.054 / 0.470 | 0.068 / 1.488 / 0.114 | 0.068 / 1.476 / 0.112 | 0.195 / 1.773 / 0.110 | 0.095 / 1.804 / 0.221 |
| Zstandard decode | 0.093 / 1.234 / 0.279 | 0.058 / 0.747 / 0.055 | 0.150 / 0.824 / 0.060 | 0.050 / 0.581 / 0.049 | 0.053 / 0.768 / 0.069 |

Release, fresh process:

| Codec | JSON lines | Runs | Text | Random | B12-like |
|---|---:|---:|---:|---:|---:|
| gzip encode | 0.640 / 2.253 / 0.961 | 0.571 / 1.986 / 0.792 | 0.543 / 1.921 / 0.804 | 5.734 / 6.376 / 6.413 | 0.937 / 2.553 / 1.141 |
| gzip decode | 0.187 / 0.572 / 0.231 | 0.126 / 0.423 / 0.127 | 0.118 / 0.411 / 0.131 | 0.108 / 0.361 / 0.093 | 0.198 / 0.646 / 0.248 |
| Brotli encode | 1.154 / 3.128 / 0.681 | 0.535 / 2.229 / 0.192 | 0.335 / 2.172 / 0.218 | 0.596 / 12.902 / 0.181 | 0.834 / 2.635 / 0.254 |
| Brotli decode | 0.161 / 3.612 / 0.330 | 0.311 / 2.938 / 0.142 | 0.242 / 2.797 / 0.124 | 0.059 / 4.219 / 0.073 | 0.297 / 3.584 / 0.198 |
| Zstandard encode | 0.412 / 3.394 / 0.747 | 0.260 / 3.000 / 0.266 | 0.261 / 2.740 / 0.264 | 0.404 / 3.064 / 0.260 | 0.286 / 2.862 / 0.399 |
| Zstandard decode | 0.196 / 1.309 / 0.382 | 0.133 / 0.922 / 0.165 | 0.242 / 1.068 / 0.172 | 0.151 / 0.678 / 0.125 | 0.139 / 0.958 / 0.194 |

Fast, warm process:

| Codec | JSON lines | Runs | Text | Random | B12-like |
|---|---:|---:|---:|---:|---:|
| gzip encode | 0.502 / 1.249 / 1.289 | 0.422 / 0.828 / 1.172 | 0.404 / 0.844 / 1.154 | 5.571 / 5.833 / 6.679 | 0.829 / 1.421 / 1.602 |
| gzip decode | 0.211 / 0.579 / 1.002 | 0.098 / 0.327 / 0.802 | 0.106 / 0.391 / 0.829 | 0.074 / 0.262 / 0.784 | 0.201 / 0.843 / 1.039 |
| Brotli encode | 0.709 / 2.593 / 0.962 | 0.334 / 2.079 / 0.315 | 0.140 / 1.926 / 0.326 | 0.456 / 16.527 / 0.104 | 0.671 / 2.505 / 0.383 |
| Brotli decode | 0.088 / 3.890 / 0.234 | 0.307 / 3.890 / 0.048 | 0.221 / 2.916 / 0.041 | 0.014 / 4.262 / 0.016 | 0.227 / 3.798 / 0.110 |
| Zstandard encode | 0.186 / 1.981 / 0.906 | 0.069 / 1.178 / 0.354 | 0.067 / 1.141 / 0.347 | 0.211 / 1.668 / 0.143 | 0.086 / 1.460 / 0.495 |
| Zstandard decode | 0.092 / 1.493 / 0.266 | 0.062 / 1.020 / 0.085 | 0.148 / 0.937 / 0.068 | 0.048 / 0.623 / 0.059 | 0.051 / 0.968 / 0.089 |

Fast, fresh process:

| Codec | JSON lines | Runs | Text | Random | B12-like |
|---|---:|---:|---:|---:|---:|
| gzip encode | 0.616 / 1.813 / 1.728 | 0.537 / 1.276 / 1.579 | 0.582 / 1.159 / 1.456 | 5.774 / 6.265 / 6.851 | 1.023 / 1.720 / 1.871 |
| gzip decode | 0.183 / 0.512 / 0.964 | 0.132 / 0.423 / 0.866 | 0.128 / 0.388 / 0.864 | 0.105 / 0.341 / 0.842 | 0.209 / 0.670 / 1.016 |
| Brotli encode | 1.061 / 3.549 / 1.228 | 0.531 / 2.690 / 0.454 | 0.317 / 2.384 / 0.448 | 0.655 / 15.091 / 0.225 | 0.886 / 2.781 / 0.515 |
| Brotli decode | 0.137 / 3.369 / 0.281 | 0.242 / 2.950 / 0.105 | 0.259 / 2.976 / 0.104 | 0.062 / 4.103 / 0.063 | 0.260 / 3.310 / 0.163 |
| Zstandard encode | 0.363 / 2.357 / 1.129 | 0.242 / 1.634 / 0.510 | 0.265 / 1.683 / 0.529 | 0.357 / 2.187 / 0.252 | 0.304 / 2.186 / 0.682 |
| Zstandard decode | 0.180 / 1.474 / 0.366 | 0.134 / 1.054 / 0.176 | 0.211 / 0.997 / 0.182 | 0.151 / 0.822 / 0.142 | 0.130 / 1.125 / 0.188 |

### C70 cause of the fast gzip loss

Commit a942c19 replaced the sliced CRC-32 tables with a one-byte loop that
wtime-aot turns into PCLMULQDQ folding. At `-O2` that works. At `-O0` the
loop ran one byte at a time, which adds about 0.5 ms per 256 KiB to every
gzip stream in both directions. Raw DEFLATE and zlib do not use it.

Putting the previous sliced CRC back into current sources at `-O0`, with
nothing else changed, removed the loss. Warm p50 in ms over 21 rotations:

| Fast gzip | Current | Current with sliced CRC | C69 |
|---|---:|---:|---:|
| Decode JSON lines | 0.728 | 0.333 | 0.371 |
| Decode random | 0.765 | 0.340 | 0.336 |
| Encode JSON lines | 1.279 | 0.742 | 1.224 |
| Encode text | 1.149 | 0.662 | 0.917 |
| Encode random | 6.927 | 6.249 | 6.193 |

### C70 fix for fast gzip

wtime-aot does not match the `-O0` loop because goosew leaves a bounds check
on the table index in it. No source form tried removed that check, so
[support.goose](src/codecs/support.goose) now has both checksums behind the
constant `CRC_FOLD`. build.sh sets it to false for `-O0` builds.

Same method with 20 observations in each of three trials, both Goose
revisions after C69 on wtime-aot v0.18.39. Median p50 in milliseconds as
**C69 / main before the fix (26bc15f) / fixed**:

| Fast gzip | JSON lines | Runs | Text | Random | B12-like |
|---|---:|---:|---:|---:|---:|
| Encode, warm | 1.126 / 1.314 / 0.778 | 0.801 / 1.140 / 0.605 | 0.827 / 1.132 / 0.604 | 5.641 / 6.247 / 5.651 | 1.327 / 1.460 / 0.924 |
| Decode, warm | 0.457 / 0.897 / 0.390 | 0.312 / 0.805 / 0.287 | 0.312 / 0.803 / 0.289 | 0.247 / 0.765 / 0.252 | 0.820 / 0.959 / 0.592 |
| Encode, fresh | 1.471 / 1.662 / 1.191 | 1.116 / 1.499 / 0.890 | 1.096 / 1.457 / 0.903 | 5.768 / 6.656 / 6.076 | 1.681 / 1.839 / 1.272 |
| Decode, fresh | 0.510 / 0.953 / 0.438 | 0.330 / 0.826 / 0.338 | 0.349 / 0.818 / 0.335 | 0.300 / 0.814 / 0.296 | 0.611 / 0.994 / 0.466 |

The fixed build beat 26bc15f in p50, p95 and throughput in every trial for all
ten decode cases and for encoding other than text when fresh and random bytes,
which won two of three. Against C69 it had the lower or equal p50 in 16 of
the 20 cases. Fresh encoding of random bytes is still about 5% slower.
At `-O2` the driver ELF kept its size, and gzip and Zstandard timings
showed no consistent change. Reproduce the before and after arms with
`tests/revision_cost.py --base 26bc15f --opts=-O0`.

### C70 output size

Encoded bytes for the 256 KiB fixtures, as **stock C / C69 / current**.
Both profiles produce the same lengths.

| Codec | JSON lines | Runs | Text | Random | B12-like |
|---|---:|---:|---:|---:|---:|
| gzip | 10,342 / 10,347 / 10,347 | 1,420 / 1,418 / 1,418 | 1,653 / 1,640 / 1,640 | 262,284 / 262,284 / 262,284 | 10,779 / 13,601 / 13,601 |
| Brotli | 4,528 / 11,632 / 6,393 | 122 / 2,110 / 143 | 127 / 175 / 333 | 262,169 / 262,169 / 262,169 | 7,626 / 5,694 / 8,445 |
| Zstandard | 4,474 / 4,169 / 4,741 | 119 / 118 / 113 | 125 / 125 / 125 | 262,181 / 262,181 / 262,181 | 7,457 / 7,161 / 5,845 |

The 109,657-byte DD JavaScript runtime, one stream without flushes:

| Format | C69 | Current | Change | Node.js |
|---|---:|---:|---:|---:|
| gzip | 31,665 | 31,665 | none | 31,211 |
| Brotli | 27,879 | 34,262 | +22.9% | 29,412 |
| Zstandard | 29,691 | 33,326 | +12.2% | 31,197 |

Brotli took its whole increase at 7204671, which replaced chained matching
with a smaller hash table without chains. The same commit moved Zstandard level 2
from the double-fast to the fast matcher, for 33,615 bytes. Some synthetic
fixtures shrank, so judge size on real files. Part of the encoder speedup
is reduced match effort. Decoder speedups have no such cost.

### C70 build cost

| | C69 | Current |
|---|---:|---:|
| encode.elf `-O0` / `-O2` | 302,008 / 388,664 | 294,874 / 324,714 |
| decode.elf `-O0` / `-O2` | 316,760 / 357,464 | 438,517 / 502,197 |
| build.sh encode decode `-O0` / `-O2` | 0.45 / 0.49 s | 0.38 / 0.41 s |

Build times are medians of seven runs with archives already downloaded.

### C70 not measured

The restored DD gzip series from C68 and C69 was not run, because the stock
DD binaries and the pinned goose-linux history were not available. There
is no evidence yet on how these changes affect DD latency or memory.
All direct tests listed in [SPEC](SPEC.md#required-harness), the package
test and the DD, worker and Pen staging tests passed in both profiles. The Inter font fixture came from the npm registry because its CDN
was blocked, and matched the pinned digest.

### Reproduce C70

Use full history, a C compiler and development files for the three stock
libraries. Set CPPFLAGS and LDFLAGS when they are outside the system path.

```bash
set -eu
taskset -c 1 python3 -B tests/revision_cost.py --opts=-O0 >c70-fast.tsv &
taskset -c 3 python3 -B tests/revision_cost.py --opts=-O2 >c70-release.tsv
wait
```
