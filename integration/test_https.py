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
import zlib

ROOT = Path(__file__).resolve().parents[1]
REV = "708f4a3dbea04904ed90250713f37163f712d692"


def replace(text, marker, value):
    if text.count(marker) != 1:
        raise ValueError(f"consumer drift at {marker}")
    return text.replace(marker, value)


def stage(build):
    link = build / "codecs"
    if not link.is_symlink():
        link.symlink_to(ROOT / "src/codecs")
    (build / "content.goose").write_bytes((ROOT / "integration/https_body.goose").read_bytes())
    host = build / "worker_host.goose"
    text = replace(host.read_text(), "import worker_tcp;", "import worker_tcp;\nimport content;")
    text = replace(text, "fn drive(c:", "fn drive(body: coding::Content&, c:")
    text = replace(text, "ddtcp::exchange(c,", "ddtcp::exchange(body, c,")
    host.write_text(text)
    tcp = build / "worker_tcp.goose"
    text = replace(tcp.read_text(), "import https;", "import https;\nimport content;")
    text = replace(text, "fn exchange(c:", "fn exchange(body: coding::Content&, c:")
    text = replace(text, "fn pump(fd:", "fn pump(body: coding::Content&, fd:")
    text = replace(text, "let ok = pump(fd,", "let ok = pump(body, fd,")
    text = replace(text, "if !ok { https::stop(c, true); }",
                   "if !ok { coding::abort_content(body); https::stop(c, true); }")
    text = replace(text, "https::feed(c, buf[..n], out);", """https::feed(c, buf[..n], out);
        if c.state >= 0 && !coding::drain_content(body, c, cancel, deadline, error) {
            if error.len == 0 { error.append("invalid or excessive content encoding"); }
            return false;
        }""")
    tcp.write_text(text)
    client = build / "worker_http.goose"
    text = replace(client.read_text(), "import worker_host;", "import worker_host;\nimport content;")
    text = replace(text, "if !ddhost::drive(c,", """var content = coding::Content {};
    if !ddhost::drive(content, c,""")
    text = text[:text.index('    if method != "HEAD" && c.response.status')] + text[text.index("    res.status = c.response.status;"):]
    text = replace(text, "res.body.append(c.response.body[..]);", """res.decoded = content.encoded;
    if content.encoded { res.body.append(content.plain[..]); }
    else { res.body.append(c.response.body[..]); }""")
    client.write_text(text)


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
    # Retain the entire upstream comparison, changing only the one old
    # expected gzip gap to require a successful DD response.
    suite = directory / "tests/dd/compare.py"
    checked = replace(suite.read_text(),
                      'assert worker(binary, directory, GZIP) == {"error": "content decoding unavailable"}',
                      'assert worker(binary, directory, GZIP) == dict(status=200, url=URL, headers=[], body_b64="emlwcGVk")')
    # A large JSON reply fills an undrained stderr pipe before the
    # legacy adapter closes its keepalive socket. Spool the test result
    # while the parent services the TLS peer and still require close.
    checked = replace(checked, "with subprocess.Popen(command, pass_fds=",
                      "with tempfile.TemporaryFile() as reply, subprocess.Popen(command, pass_fds=")
    checked = replace(checked, "stdout=app, stderr=subprocess.PIPE", "stdout=app, stderr=reply")
    checked = replace(checked, "_, data = proc.communicate(timeout=7)",
                      "proc.communicate(timeout=7)\n                        reply.seek(0)\n                        data = reply.read()")
    suite.write_text(replace(checked, "GAP native Goose gzip remains unsupported",
                            "ok native Goose gzip via shared decoder"))
    sys.path.insert(0, str(directory / "tests/dd"))
    from compare import compare, worker, build_reference, oracle, certificates, expected_worker, FIXED, GZIP
    import native
    prepare = native.stage_worker
    def staged_worker():
        prepare()
        stage(directory / "build")
    native.stage_worker = staged_worker
    build_reference()  # Separate libcurl oracle and explicitly selected fallback
    certificates(directory)
    for profile in ("fast", "release"):
        binary = native.build(profile)
        elf = binary.read_bytes()
        assert elf[:6] == b"\x7fELF\x02\x01"
        off, = struct.unpack_from("<Q", elf, 32)
        size, count = struct.unpack_from("<HH", elf, 54)
        types = {struct.unpack_from("<I", elf, off+i*size)[0] for i in range(count)}
        assert 1 in types and not types.intersection((2, 3))
        compare(binary, directory)
        plain = random.Random(19).randbytes(78000) + b"ab"*90000
        wire = gzip.compress(plain, mtime=0)
        assert len(wire) > 4 * 16384
        for payload in (FIXED, GZIP, fixture(zlib.compress(plain), b"deflate"), fixture(wire, b"GZip")):
            ref = expected_worker(oracle(directory, payload))
            if payload != FIXED:
                ref["headers"] = [h for h in ref["headers"]
                                  if h[0].lower() not in ("content-encoding", "content-length")]
            candidate = worker(binary, directory, payload)
            assert candidate == ref, (candidate.keys(), ref.keys())
        assert worker(binary, directory, GZIP) == worker(binary, directory, GZIP, mode="decode")
        assert base64.b64decode(candidate["body_b64"]) == plain
        assert candidate["headers"] == [["X-Body", "yes"]]
        error = {"error": "invalid or excessive content encoding"}
        for bad in (wire[:-1], wire+b"!", wire[:-1]+bytes([wire[-1]^1]),
                    gzip.compress(bytes(8388609), mtime=0)):
            assert worker(binary, directory, fixture(bad)) == error
        assert worker(binary, directory, fixture(wire, b"br")) == error
        assert worker(binary, directory, fixture(wire, b"gzip, gzip")) == error
        assert worker(binary, directory, fixture(wire, b"gzip\r\nContent-Encoding: identity")) == error
        assert worker(binary, directory, fixture(wire, b"deflate")) == error
        chunks = (b"HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n\r\n"
                  + b"".join(b"%x\r\n" % len(wire[i:i+1281]) + wire[i:i+1281] + b"\r\n"
                             for i in range(0, len(wire), 1281)) + b"0\r\n\r\n")
        chunk_ref = expected_worker(oracle(directory, chunks))
        chunk_ref["headers"] = [h for h in chunk_ref["headers"]
                                if h[0].lower() not in ("content-encoding", "content-length")]
        assert worker(binary, directory, chunks) == chunk_ref
        assert worker(binary, directory, chunks, mode="decode") == chunk_ref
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
