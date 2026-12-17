# Contributing to goose-codecs

Each plan must state both the immediate result and its place in the long-term
design. Include fixtures, reference implementations and a measurable exit test.

* **Near term** — test gzip, raw DEFLATE, zlib, Brotli and Zstandard incrementally on
  goosew direct Wasm → wtime-aot. Prove DD chunk and Pen export behavior against
  disposable pinned consumer trees, with bounded output and explicit fallback.
  Prove bounded gzip decoding at the HTTPS worker boundary with independent TLS fixtures.
  Pin real DD wire responses and compare HTTPS worker results with the independent libcurl path.
  Check bounded Brotli decoding against stock and real WOFF2 data.
  Exercise bounded Zstandard decode across window wraps, stock flushes and frame sequences.
  Verify direct decoding alongside stock checks on DD and Pen output.
  Measure DD throughput and wire size before changing compression strategy.
  Profile the unchanged HTTPS B12 public gzip workload. Preserve incremental output and bounded history while reducing the measured CPU cost.
  Protect the greedy probe budget, backward distance and exact segment lengths.
  Compare matcher and full DD costs separately against C50. Carry the measured
  bottleneck into the next change and preserve the bounded encoder owner.
  Use C52 for deployment-profile decisions. Rebuild both restored servers
  and repeat five balanced cohorts before attributing small CPU differences.
  Keep -O0 evidence and identity controls visible. Use C53 to separate
  encoder work from queue, scheduler and guest costs under the same traffic.
  Recheck proposals in the uninstrumented C52 cohorts before shipping. Preserve
  wire and memory bounds before considering changes to match selection.
  Keep the C54 twice-rebased history fixture across greedy and lazy levels.
  Measure short and compressible streams too. Distinguish slower probing
  from faster whole writes and repeat both DD profiles before release.
  Keep the paired B12 native stock benchmark on identical backups. Separate process CPU from request latency and report throughput alongside wire checks.
  Test bounded delivery and cancellation across the pinned Scriptw worker boundary.
  Exercise actual suspended guests, incremental wire visibility and lane-owned encoder state through the DD public poll loop.
  Check negotiated streams on restored stock deployments and rollback using the same pinned Linux harness.
  Pair native startup validation and streaming on both restored versions. Compare cold and warm DD traffic before changing compilation or caching.
  Cross live deploy and rollback with two open streams in every coding. Keep each encoder with its accepting generation through bounded drain.
  Check committed streams with both separate executors and one shared DD core. Keep completion ownership and lane-specific codec cancellation observable.
  Keep the full native release gate separate. Require owner-routed encoder writes and cancellation for all DD job kinds before enabling the full service.
  Use the C48 provider for both full DD and the measured public selector. Keep per-operation credit and cancellation on the executor that holds the stream. Test memory high-water under concurrent large jobs.
  Preserve the C49 descriptor checks across generation handoff. Measure state reuse under all 16 concurrent routes before optimizing fragment transfer.
  Keep C50 page recycling and kernel samples. Extend saturated tests to other codings and account for aggregate admitted bytes before increasing concurrency.
  Check eventfd identities in the kernel for both encoder and guest lanes. Keep wakeups scoped to a generation across replacements.
  Validate negotiated bytes against committed Goose restore frames from an empty directory through restart. Keep the full DD launch gate separate until one executable owns publication and delivery.
  Preserve generation ownership through encoder trailers, resets and lane reuse. Verify cancellation after the first decoded chunk.
  Attribute DD latency on restored routes to interpreter steps, executor waits, transport and encoder work before tuning.
  Require observed producer suspension and writer backpressure before manual test release. Record timer misses alongside latency distributions.
  Compare stock, interpreted and native DD under held and reset clients. Preserve the C34 pin and isolate canceled guests.
  Keep socket delivery under a fixed credit bound and compare whole requests with the same stock DD guest.
* **Long term** — keep the per-encoder state and wire contracts reusable across
  consumers. Tie generation selection to the durable DD commit and preserve cancellation and flow control across restart.
  Evolve bounded sink interfaces and format capabilities without
  leaking HTTP policy or project-specific allocation into the codecs. Keep Zstandard
  history across jobs and track memory per concurrent response. Extend the bounded decoder
  contract to additional consumer adapters with independent malformed-stream tests.
  Preserve delivery semantics through eventual native threads and suspended guest continuations.
  Test end-to-end flow control and cancellation through a live TLS relay before claiming proxy parity.

Ship small verified parts of that architecture. Where a shortcut would duplicate,
delay or force rework of the durable design, skip it and explain why in the
change. Update [SPEC.md](SPEC.md), run both profiles, and retain upstream
licenses and change notices. C-backed oracles stay outside the shipped build.
Do not change consumer defaults.

This is a greenfield project. Re-architect freely, break internal APIs and
delete superseded code whenever that reduces long-term effort or maintenance.
Discard provisional scaffolding and compatibility shims when they no longer
serve an external contract. Preserve the relevant protocol and codec standards,
consumer behavior and mandatory direct Goose AOT path. Update the specification,
tests and consumer fixtures alongside internal changes.

Checkpoint continuously. After each coherent tested increment, commit and
push directly to main of private mewhhaha/goose-codecs, then compare the remote
SHA with local HEAD. Preserve the local commit and promptly report a blocked
push. Never force-push, overwrite others' work, publish private data or
secrets, or push to DD, Pen or wtime.

Use C55 to separate per-frame queue time, runnable delay and logical
traffic for the two-CPU workload. Keep ownership local during any copy
reduction. Preserve the single-credit protocol and compare uninstrumented
balanced series before attributing throughput to the change.

Preserve C56 as an isolated sizing experiment. Keep both encoder owners
in the ordinary service. Next measure bounded notification coalescing
with the same wire and parked-client tests. Require wins on both wall
latency and throughput before changing scheduling. Keep a future native
thread implementation subject to the same ownership and credit limits.

Use the C57 negative result when considering queue changes. Measure
redundant copies and wakeups separately before adding a competing queue.
Keep the credit and cancellation checks for any future native scheduler.

Maintain READINESS.md alongside the spec. Verify detached consumers from
PACKAGE in both profiles and preserve licenses and embedded decoder assets.
Prioritize a measured application bottleneck with matched throughput, p95,
wire and cancellation checks. Leave notification scheduling alone absent
material repeatable evidence. Long-term release requires independently
reviewed bounds, real consumer entry points and reproducible paired gates.

For C59 and its successors, preserve exact prior framing on the matched
traffic and include the fixed filter cost in owner capacity planning.
Measure the remaining fast-build CPU gap with paired DD and stock traffic.
Over time favor smaller per-stream history and independent throughput
evidence across real inputs. Avoid fixture-specific shortcuts, weaker
levels and speculative queue changes.

C60 compares the single-piece owner with the original writer, including
the fallback boundary and failed writes. Keep the output budget distinct
from transient scratch memory. Next isolate fast-build CPU and shared-host
tail variance with all paired trials retained. Longer term, require both
consumer-level gains and bounded resident memory under sustained mixed
traffic before changing the worker or stream model.

C61 rejected duplicating the per-literal update after mixed public
results. Keep the paired-boundary stream test. For the next fast-build
investigation, measure helper calls in the direct backend alongside the
same HTTP control. Prefer improvements to generated code that keep one
source of truth for token and history updates.

C62 isolates the cost of enabling broader fast-profile inlining. Preserve
the C60 package. Keep the six neighboring payloads and frame digests in
the normal suite. For any future compiler improvement, require a scoped
implementation, matched DD throughput and p95 in both profiles, plus
build time, code size and memory evidence. A win in an isolated encoder
does not justify changing unrelated guest or host code generation.

Use the [per-workload runtime gate](PERFORMANCE.md) for all performance changes. Keep stock losses visible.
