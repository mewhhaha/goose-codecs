# Private source package and release gates

The supported build targets Linux x86-64 with the exact goosew and wtime-aot
archives in build.sh. These source checks do not authorize deployment or a
change to a consumer default. Gate IDs and commands refer to [SPEC.md](SPEC.md).
Some tests need the full private checkouts and are intentionally absent from
the source distribution.

| Boundary | Required evidence | Current limit |
|---|---|---|
| Source distribution | C58 detached application, exact manifest, data tables, license inventory and two identical builds of the archive | Private source only. No signing, binary distribution or compatibility promise for internal APIs. |
| Candidate build | tests/audit.py traces direct memory64 Wasm and x64 native AOT. Each ELF must have a load segment, no interpreter and no dynamic segment. | Build tools have host dependencies. Other architectures and tool revisions are unverified. |
| DEFLATE, zlib, gzip | C1–3, C6, C14, C58 and C59 use independent encode and decode with chunk and flush boundaries | A resident DEFLATE writer declares about 420 KiB. HTTP deflate means zlib. One gzip member. No preset dictionary or verified >4 GiB input. |
| Brotli | C4 and C16, stock decoder, dictionary and WOFF2 payload fixtures | Encoder uses WBITS=16. Standard decoder windows 10–24. No external dictionary or whole-font implementation. |
| Zstandard | C5, C17 and C19 validate compressed blocks, frame checksums and bounded sequences | One frame and 8 MiB window by default. Explicit sequence limits up to 65536 frames and 64 MiB. No external dictionary. |
| Streaming and memory | C6–7 and C14–19 check flush visibility, rejection, truncation, cancellation and RSS on named fixtures | Drain each output. Decoder plaintext stays provisional until EOF and successful finish. No guarantee for arbitrary caller retention or simultaneous bodies. |
| DD and Pen | integration/test_dd.py, test_workers.py and test_pen.py compare staged consumers. Routed owner gates additionally require private Linux. | Staged opt-in paths. Keep fallback and availability negotiation. No rollout, native-thread parity or all-traffic latency guarantee. |
| DD capacity | C52, C58–61 and [C64](SPEC.md#c64-measured-results) compare a fixed guest, client count and eight-flush wire against native stock DD | Two CPUs and loopback. C60 release beat stock in the two-client gzip series. Fast trailed stock. C62 improved fast rates at the cost of a 2.77× larger fast ELF. C64 reduced sparse writer retention and won release throughput in 6/6 original trials, p95 in 3/6. C56–57 and C61–63 are experiments only. |
| HTTPS and release | Separate consumer gates, independent review and local and hosted evidence at release pins | No HTTPS exercise in C58. Missing credentials or a blocked hosted run cannot satisfy a gate. |

## Reproduce

From a clean source checkout run the following with the pinned Python
dependencies and strace available. Keep the resulting archive private.

```sh
python3 package.py > /tmp/goose-codecs.tar.gz
for opt in -O0 -O2; do
    GOOSE_OPT=$opt GOOSEW_DAEMON=0 .venv/bin/python tests/test_package.py
done
```

PACKAGE lists the files relative to the root. Archive entries have fixed
ordering, permissions, timestamps and ownership. Byte equality is tested
within the same Python and zlib environment. No Git history, compiler,
test corpus, checkout path, cache or build output is included. Retain
THIRD_PARTY.md and licenses when copying the code. See README.md for the
application import model.
