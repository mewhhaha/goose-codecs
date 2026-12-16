"""DD fetch to wire. Supply a separate goose-linux checkout to require the pool."""
from pathlib import Path
import random
import re
import struct
import subprocess
import sys
import tempfile
import zlib

import brotli
import zstandard

from consumer import ROOT, OUT
from test_dd import chunk, drain_brotli
from worker_host import stage

SEP = b"\r\n\r\n"
MODES = ("gzip", "deflate", "br", "zstd")


def request(path, accept, body):
    return (f"POST /{path} HTTP/1.1\r\nHost: local\r\nAccept-Encoding: {accept}\r\n"
            f"Content-Length: {len(body)}\r\n\r\n").encode() + body


def stock(mode, parts, complete=True):
    if mode == "br":
        dec = brotli.Decompressor()
        result = [drain_brotli(dec, part) for part in parts]
        assert dec.is_finished() == complete
    else:
        dec = (zstandard.ZstdDecompressor().decompressobj() if mode == "zstd" else
               zlib.decompressobj(31 if mode == "gzip" else 15))
        result = [dec.decompress(part) for part in parts]
        assert dec.eof == complete and not dec.unused_data
    return result


def serial(req, failed=False):
    out = []
    for name in ("dd_entry", "dd_guest"):
        p = subprocess.run([OUT / (name+".elf")], input=req, capture_output=True, timeout=10)
        assert p.returncode == (3 if failed else 0) and not p.stderr, (name, p.returncode, p.stderr[:256])
        out.append(p.stdout)
    assert out[0] == out[1], "guest and HTTP control disagree"
    return out[0]


def case(path, accept, body, mode, status=200):
    req = request(path, accept, body)
    failed = path == "fail"
    ref = serial(req, failed)
    head, data = ref.split(SEP, 1)
    assert f" {status} ".encode() in head
    if mode is None:
        assert b"content-encoding:" not in head and data == (body if status == 200 else b"")
    else:
        assert b"content-encoding: "+mode.encode()+b"\r\n" in head+SEP
        if path == "buffer":
            assert stock(mode, [data]) == [body]
        else:
            parts = []
            while data and data != b"0\r\n\r\n":
                part, data = chunk(data)
                parts.append(part)
            assert data == (b"" if failed else b"0\r\n\r\n")
            plain = stock(mode, parts, not failed)
            assert plain[0] == body[:1] and b"".join(plain) == (body[:1] if failed else body)
    return req, ref, -1 if failed else -2


def frame(requests, rounds, flow=0):
    return struct.pack("<BIB", len(requests), rounds, flow) + b"".join(
        struct.pack("<I", len(r))+r for r in requests)


def verify(wire, cases, rounds, flow=0):
    pos = 0
    for turn in range(rounds):
        responses = [[] for _ in cases]
        done = set()
        order = []
        while len(done) < len(cases):
            lane, op, n = struct.unpack_from("<BbI", wire, pos)
            pos += 6
            assert lane < len(cases) and lane not in done and n <= 61440 and pos+n <= len(wire)
            responses[lane].append(wire[pos:pos+n])
            pos += n
            order.append(lane)
            if op == 7:
                assert n > 0
                continue
            done.add(lane)
            _, ref, result = cases[lane]
            if flow == 2 and turn == 0 and lane == 0:
                _, tail = chunk(ref.split(SEP, 1)[1])
                ref, result = ref[:-len(tail)], -1
            assert op == result and (op != -1 or n == 0)
            assert b"".join(responses[lane]) == ref, (lane, turn, op)
        if flow and turn == 0:
            # Credit for lane zero follows the other lane's complete response.
            assert order == [0, 0]+[1]*len(responses[1])+[0]*(len(responses[0])-2)
            assert responses[0][0].endswith(SEP) and chunk(responses[0][1])[1] == b""
    assert pos == len(wire)


def run(elf, cases, rounds=2, flow=0, trace=None):
    cmd = [elf]
    if trace:
        cmd = ["strace", "-qq", "-e", "clone,wait4,eventfd2,close", "-o", trace, elf]
    p = subprocess.run(cmd, input=frame([c[0] for c in cases], rounds, flow),
                       capture_output=True, timeout=30)
    assert p.returncode == 0 and not p.stderr, (p.returncode, p.stderr[:256])
    verify(p.stdout, cases, rounds, flow)
    if trace:
        lines = trace.read_text()
        children = re.findall(r"clone\(.*\)\s+= (\d+)", lines)
        joined = re.findall(r"wait4\(\d+, .*WEXITSTATUS\(s\) == 0.*\)\s+= (\d+)", lines)
        assert len(set(children)) == 2 and sorted(children) == sorted(joined), lines[-1024:]
        fd, = re.findall(r"eventfd2\(.*\)\s+= (\d+)", lines)
        assert re.search(rf"close\({fd}\)\s+= 0", lines)


def fixtures(src):
    js = (src / "dd_web_runtime.js").read_bytes()
    a, b = js[:49152], js[-43008:]
    assert a != b and len(a) == 49152
    yield (case("buffer", "identity", a, None), case("buffer", "*;q=0,identity;q=0", b, None, 406)), 0
    yield (case("buffer", "zstd, gzip;q=0.5", b, "zstd"),
           case("buffer", "gzip", random.Random(9).randbytes(49152), None)), 0
    for i, mode in enumerate(MODES):
        other = MODES[(i+1) % len(MODES)]
        pair = (case("stream", mode, a, mode), case("buffer", other, b, other))
        yield pair, 1
        yield pair, 2
        yield (case("short", mode, a, None), case("short", mode+", identity;q=0", b, None, 503)), 0
        yield (case("fail", mode, b, mode), case("stream", other, a, other)), 0


def check(work, checkout=None):
    _, entry, serial_entry = stage(work / "single")
    subprocess.run([sys.executable, "tests/audit.py", entry, serial_entry], cwd=ROOT,
                   timeout=200, check=True)
    vectors = list(fixtures(entry.parent))
    print("PASS C23 DD guest and serial HTTP control, four stock decoders")
    if not checkout:
        print("NOT RUN C24 process workers require a private goose-linux checkout")
        return
    audit, source, _ = stage(work / "pair", checkout)

    def exercise(elf):
        for cases, flow in vectors:
            run(elf, cases, flow=flow)
        run(elf, vectors[3][0], 32, 2, work / "trace")
        print("PASS C24 136 lane responses, resume, cancel, reuse and both joins")

    audit.audit(source, exercise)


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) > 2:
        raise SystemExit("run with assertions enabled, optionally supply goose-linux checkout")
    with tempfile.TemporaryDirectory() as tmp:
        check(Path(tmp), *sys.argv[1:])
