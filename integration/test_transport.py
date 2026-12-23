"""Required paired mode exercises both the pipe and socket worker gates."""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile

from consumer import ROOT, dd
from test_workers import check, stock, MODES
from worker_host import host_tree, module, LINUX


def decode(wire, mode):
    if mode == "identity":
        return wire
    return stock(mode, [wire])[0]


def stage(work, checkout):
    src = dd(work / "dd").parent
    linux = host_tree(work, checkout, src)
    lib = linux / "integration"
    transport = module(lib / "transport.py")
    sockets = module(lib / "transport_check.py")
    interpreted = module(lib / "scriptw.py").interpreted
    tcp = src / "platform/tcp.goose"
    old = tcp.read_text()
    tcp.write_text(old[:old.index("// The native layer")] + (lib / "tcp.goose").read_text() + "\n" +
                   old[old.index("// A queued"):old.index("// Drain notifications")])
    adapter = (ROOT / "integration/dd_response.goose").read_text()
    adapter = adapter.replace("import std;\nimport os;\n", "").replace("import dd_http;\n", "")
    adapter += """
fn deliver(lane: i64, req: const HttpRequest&, fields: const u8[:], body: const u8[:]) {
    respond(lane,req,200,fields,body,32768);
}
"""
    entry = transport.stage(src, interpreted, adapter)
    return module(linux / "tests/audit.py"), entry, transport, sockets


def verify(elf, transport, sockets):
    for mode in ("identity", *MODES):
        sockets.lifecycle(elf, mode, decode, transport.expected)
    body = (b"repeatable text "*3072)
    with sockets.serve(elf, 3) as (port, stats):
        for header, mode in [("gzip;q=0.4, zstd", "zstd"), ("br;q=0, gzip", "gzip"),
                             ("identity", "identity")]:
            packet = sockets.request(body, header).replace(b"POST / ", b"POST /buffer ")
            wire = sockets.exchange(port, packet, mode)
            assert decode(wire, mode) == transport.expected(body)
    assert not stats["rejected"] and not stats["cancelled"]


def prerequisites(checkout):
    if not checkout:
        raise SystemExit("REQUIRED private goose-linux checkout missing. Set GOOSE_LINUX or pass its path.")
    if subprocess.run(["git", "-C", checkout, "cat-file", "-e", LINUX+"^{commit}"]).returncode:
        raise SystemExit("REQUIRED private goose-linux revision unavailable: "+LINUX)


def paired(gates):
    parser = argparse.ArgumentParser()
    parser.add_argument("checkout", nargs="?", default=os.environ.get("GOOSE_LINUX"))
    parser.add_argument("--required", action="store_true")
    args = parser.parse_args()
    policy = os.environ.get("GOOSE_REQUIRE_LINUX", "0")
    if not __debug__ or policy not in ("0", "1"):
        raise SystemExit("Enable assertions and use GOOSE_REQUIRE_LINUX=0 or 1")
    if not args.checkout and not args.required and policy == "0":
        print(f"::notice::{gates} NOT RUN. No private goose-linux checkout. See SPEC.md.")
        return None
    prerequisites(args.checkout)
    return args.checkout


if __name__ == "__main__":
    checkout = paired("C24 and C26")
    if checkout:
        # Workers inherit stdin, and the pinned check rejects any socket they
        # hold. Some runners supply a socket as stdin.
        with open(os.devnull) as null:
            os.dup2(null.fileno(), 0)
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            check(work / "control", checkout)
            audit, source, host, driver = stage(work / "socket", checkout)
            audit.audit(source, lambda elf: verify(elf, host, driver))
