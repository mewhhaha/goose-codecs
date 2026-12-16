"""Opt in an isolated copy of the pinned HTTPS DD worker to shared gzip."""
import base64
import gzip
import io
import os
from pathlib import Path
import random
import struct
import subprocess
import sys
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]
REV = "fa41f1c6b8acd3ac6c46b7c849bed6bbdad043e1"


def replace(text, marker, value):
    if text.count(marker) != 1:
        raise ValueError(f"consumer drift at {marker}")
    return text.replace(marker, value)


def stage(build):
    (build / "codecs").symlink_to(ROOT / "src/codecs")
    host = build / "worker_host.goose"
    trust, drive = host.read_text().split("fn drive(")
    host.write_text(trust.rstrip()+"\n")
    drive = "fn drive(content: Content&, " + drive
    drive = replace(drive, "https::stop(c, true);",
                    "codecs::cancel(content.decoder); https::stop(c, true);")
    drive = replace(drive, "https::feed(c, buf[..n], out);", """https::feed(c, buf[..n], out);
        if c.state >= 0 && !drain_content(content, c, deadline) {
            if https::active(c) { https::finish(c, https::CANCELLED, out); }
            if out.len > 0 { transmit(out[..]); }
            error.append("invalid or excessive content encoding");
            return false;
        }""")
    client = build / "worker_http.goose"
    text = replace(client.read_text(), "import worker_host;", """import worker_host;
import os;
import fixture;
import codecs.stream;
import codecs.decode;""")
    text = replace(text, "if !ddhost::drive(c,", """var content = Content {
        decoder: codecs::decoder(codecs::GZIP, http1::MAX_BODY, http1::MAX_BODY), ..
    };
    if !drive(content, c,""")
    text = text[:text.index('    if method != "HEAD" && c.response.status')] + text[text.index("    res.status = c.response.status;"):]
    text = replace(text, "res.body.append(c.response.body[..]);", """res.decoded = content.encoded;
    if content.encoded { res.body.append(content.plain[..]); }
    else { res.body.append(c.response.body[..]); }""")
    client.write_text(text + (ROOT / "integration/https_body.goose").read_text() + drive)


def fixture(data, coding=b"gzip"):
    return (b"HTTP/1.1 200 OK\r\nContent-Encoding: " + coding +
            b"\r\nX-Body: yes\r\nContent-Length: %d\r\n\r\n" % len(data)) + data


def verify(directory):
    tools = directory / "build/tools"
    os.environ["PATH"] = os.pathsep.join(map(str, [tools / "goose-to-wasm-v2026.6-5-linux-x64/bin",
                                                   tools, os.environ["PATH"]]))
    for cmd in [["sh", "scripts/toolchain.sh"], [sys.executable, "tests/check-tools.py"],
                [sys.executable, "scripts/prepare.py"]]:
        subprocess.run(cmd, cwd=directory, check=True, timeout=240)
    sys.path.insert(0, str(directory / "tests/dd"))
    from compare import (worker, stage_worker, build_reference, oracle, compile_test,
                         certificates, expected_worker, FIXED, GZIP)
    build_reference()  # C-backed oracle only
    stage_worker()
    stage(directory / "build")
    certificates(directory)
    for profile in ("fast", "release"):
        binary, = compile_test("worker", "aot", profile, directory / "tests/dd")
        elf = binary.read_bytes()
        assert elf[:6] == b"\x7fELF\x02\x01"
        off, = struct.unpack_from("<Q", elf, 32)
        size, count = struct.unpack_from("<HH", elf, 54)
        types = {struct.unpack_from("<I", elf, off+i*size)[0] for i in range(count)}
        assert 1 in types and not types.intersection((2, 3))
        plain = random.Random(19).randbytes(78000) + b"ab"*90000
        wire = gzip.compress(plain, mtime=0)
        assert len(wire) > 4 * 16384
        for payload in (FIXED, GZIP, fixture(wire, b"GZip")):
            ref = expected_worker(oracle(directory, payload))
            if payload != FIXED:
                ref["headers"] = [h for h in ref["headers"]
                                  if h[0].lower() not in ("content-encoding", "content-length")]
            candidate = worker(binary, directory, payload)
            assert candidate == ref, (candidate.keys(), ref.keys())
        assert base64.b64decode(candidate["body_b64"]) == plain
        assert candidate["headers"] == [["X-Body", "yes"]]
        error = {"error": "invalid or excessive content encoding"}
        for bad in (wire[:-1], wire+b"!", wire[:-1]+bytes([wire[-1]^1]),
                    gzip.compress(bytes(8388609), mtime=0)):
            assert worker(binary, directory, fixture(bad)) == error
        assert worker(binary, directory, fixture(wire, b"br")) == error
        assert worker(binary, directory, fixture(wire)[:-100], stall="cancel") == {"error": "cancelled"}
        print(profile, "DD gzip TLS records, metadata, bounds, errors, cancellation OK")


def main():
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit("python3 integration/test_https.py /path/to/goose-https")
    with tempfile.TemporaryDirectory() as tmp:
        snapshot = subprocess.check_output(["git", "-C", sys.argv[1], "archive", REV])
        with tarfile.open(fileobj=io.BytesIO(snapshot)) as a:
            a.extractall(tmp, filter="data")
        verify(Path(tmp))


if __name__ == "__main__":
    main()
