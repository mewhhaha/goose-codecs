# DD response fixture for goose-https

C34 builds the staged C29 producer on Linux x86-64 and captures the raw
HTTP/1.1 response at the client socket. A separate harness feeds those
same bytes into a TLS 1.3 peer for the existing DD outbound worker. No
code, generated records or credentials are copied into a consumer repo.
This is an offline replay. C29 separately checks live delivery and timing.

## Reproduce

Run from the goose-codecs checkout with C29's pinned tools, Python
dependencies and strace. Use a private checkout of goose-linux containing
`810669c078226b2a45bd99a95ae6843781329200`. For the second command use
goose-https at `cdda603a3af6a16af31473a23447cce24f683f72`, including
that project's documented test prerequisites for OpenSSL, GCC and
libcurl with all four codings. Both selectors read git archives of
these exact commits. Neither needs SQLite, a stock DD binary, additional
GitHub permissions or consumer changes.

```sh
set -eu
export GOOSEW_DAEMON=0
for opt in -O0 -O2; do
    export GOOSE_OPT="$opt"
    profile=release
    if [ "$opt" = -O0 ]; then profile=fast; fi
    records="$(mktemp -d)/records"
    python3 integration/https_producer.py ../goose-linux "$records"
    python3 integration/https_wire.py ../goose-https "$records" "$profile"
done
```

The producer alone is sufficient for a consumer-owned test. Invoke it
as a subprocess to isolate Python module names, require exit code zero
and use a new output directory under a disposable parent. The launcher
prints build diagnostics and stats. Only the output directory is the API.
It appears after successful audit, capture, decode and process teardown.
Each request uses a fresh loopback connection with Host
`fixture.example.com`, Connection close and its explicit Accept-Encoding.
The server is a private direct-AOT stage of DD
`ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae`. Guest SHA-256 is
`fcb77302a99ed82e933e2d2eed051d3b162d93a22e285537cead398727f6c21d`.

## Adapter contract

`manifest.json` version 1 contains dd, linux, guest_sha256 and records.
Its SHA-256 is
`52471696d3ae683c596d7940b6c2d666829f5ce79c649e256cbddb0216540b5b`.
Each record contains file, route, coding, complete, wire_sha256 and
decoded_sha256. Expect all 15 combinations of the following routes with
identity, gzip, deflate (zlib), br and zstd. The 320 KiB per-capture
ceiling bounds the test client only. The producer still uses 64 KiB
queue packets. Files named `<route>.<coding>.http` start at the status
line and include the original headers and chunk framing through EOF.

| Route | Decoded content | Peer behavior |
|---|---|---|
| stream | `first\n` then UTF-8 `second 猫\n` | Send verbatim, expect status 200 and x-stream yes |
| bulk | Python 3.12 `random.Random(42).randbytes(32768) * 8` | Send verbatim, expect status 200 and exact bytes |
| broken | Prefix `partial` only | Send verbatim, close immediately, require incomplete response |

Check the file digest before sending. Keep the original chunk sizes and
framing. A broken record has no terminating HTTP chunk. Its decoded
hash describes only the prefix visible before failure. Never publish
that prefix as a successful response.

With the pinned HTTPS harness, pass a complete file as the third
argument to `tests/dd/compare.py`'s
`worker(binary, directory, wire, mode="goose-coded")`. Compare the
decoded body hash and the entire JSON result with the independently
selected `mode="decode"` libcurl path. The Goose-mode peer asserts zero
legacy transfers. For a broken record select the existing partial-close
branch by assigning `peer.PARTIAL = wire` in the isolated test process
before calling the worker. Require exactly
`{"error": "incomplete response"}`. See [the adapter](integration/https_wire.py).
Both ends use their respective pinned goosew direct and wtime-aot builds.
The producer traces the build and inspects ELF segments. The receiver
uses its own verified toolchain and is checked for dynamic dependencies.
Only the separate old-transport oracle uses C. Trust roots and keys are
generated in the disposable TLS fixture.

A live TLS relay with cross-socket cancellation and simultaneous credit
limits is a separate gate. The capture proves wire interoperability and
the C29 tests cover suspension, disconnection and backpressure on the
producer. No production proxy or persistent control plane runs here.
