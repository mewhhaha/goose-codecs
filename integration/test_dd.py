"""Check actual DD selection, encode_work and wire output in the opt-in build."""
import concurrent.futures
import itertools
from pathlib import Path
import random
import subprocess
import tempfile
import unittest
import zlib

import brotli
import zstandard

from consumer import build, decoded, dd, OUT


def response(path, accept, body, status=0, *, zstd=True, binary=None):
    request = (f"POST /{path} HTTP/1.1\r\nHost: local\r\nAccept-Encoding: {accept}\r\n"
               f"Content-Length: {len(body)}\r\n\r\n").encode() + body
    cmd = binary or OUT / ("dd_entry.elf" if zstd else "dd_disabled.elf")
    p = subprocess.run([cmd], input=request, capture_output=True, timeout=5)
    if p.returncode != status:
        raise AssertionError((p.returncode, p.stderr))
    return p.stdout.split(b"\r\n\r\n", 1)


def chunk(wire):
    n, rest = wire.split(b"\r\n", 1)
    size = int(n, 16)
    if size == 0 or rest[size:size+2] != b"\r\n":
        raise AssertionError("invalid or premature terminal chunk")
    return rest[:size], rest[size+2:]


def drain_brotli(reader, part):
    """Drain pending output before attributing any bytes to the next flush."""
    result = reader.process(part)
    while not reader.is_finished():
        more = reader.process(b"")
        if not more:
            break
        result += more
    return result


class DD(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with tempfile.TemporaryDirectory() as work:
            build("decode", dd(Path(work) / "enabled"), dd(Path(work) / "disabled", zstd=False))

    def test_chunked(self):
        for mode, window in [("gzip", 31), ("deflate", 15), ("br", None), ("zstd", "zstd")]:
            data = random.Random(5).randbytes(200000) + b"ab"*100000
            head, wire = response("stream", mode, data)
            self.assertIn(b"transfer-encoding: chunked", head)
            self.assertIn(b"content-encoding: " + mode.encode(), head)
            self.assertIn(b'ETag: W/"test"'.lower(), head.lower())
            reader = (zstandard.ZstdDecompressor().decompressobj() if mode == "zstd"
                      else zlib.decompressobj(window) if window else brotli.Decompressor())
            def decode(part):
                if window:
                    return reader.decompress(part)
                return drain_brotli(reader, part)
            at = 0
            flushed = []
            for n in itertools.cycle([1, 257, 32768, 3, 65537, 8191]):
                part, wire = chunk(wire)
                flushed.append((part, data[at:at+n]))
                self.assertEqual(decode(part), data[at:at+n])
                self.assertFalse(reader.eof if window else reader.is_finished())
                at += n
                if at >= len(data):
                    break
            trailer, wire = chunk(wire)
            self.assertEqual(decode(trailer), b"")
            self.assertTrue(reader.eof if window else reader.is_finished())
            self.assertEqual(wire, b"0\r\n\r\n")

            self.replay("zlib" if mode == "deflate" else mode, flushed, trailer)

    def replay(self, mode, flushed, trailer):
        # Never feed the next compressed chunk to the direct decoder until
        # this flush is visible. Read and write concurrently for large chunks.
        size = sum(len(data) for _, data in flushed)
        total = sum(len(wire) for wire, _ in flushed)+len(trailer)
        cmd = [OUT / "decode.elf", mode, str(total), str(size), "1", "4093"]
        with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as p:
            with concurrent.futures.ThreadPoolExecutor(2) as io:
                def feed(wire):
                    p.stdin.write(wire)
                    p.stdin.flush()

                try:
                    for wire, data in flushed:
                        reading = io.submit(p.stdout.read, len(data))
                        io.submit(feed, wire).result(timeout=10)
                        self.assertEqual(reading.result(timeout=10), data)
                    io.submit(feed, trailer).result(timeout=10)
                    p.stdin.close()
                    self.assertEqual(p.wait(timeout=5), 0)
                    self.assertEqual(p.stdout.read(), b"")
                finally:
                    if p.poll() is None:
                        p.kill()

    def test_selection_and_fallback(self):
        body = b"example " * 2048
        head, data = response("buffer", "zstd, gzip;q=0.5", body)
        self.assertIn(b"content-encoding: zstd", head)
        reader = zstandard.ZstdDecompressor().decompressobj()
        self.assertEqual(reader.decompress(data), body)
        self.assertEqual(decoded("zstd", data, len(body)), body)
        self.assertTrue(reader.eof and not reader.unused_data)
        head, data = response("buffer", "zstd;q=0, gzip", body)
        self.assertIn(b"content-encoding: gzip", head)
        self.assertEqual(zlib.decompress(data, 31), body)
        self.assertEqual(decoded("gzip", data, len(body)), body)
        head, data = response("buffer", "zstd, gzip;q=0.5", body, zstd=False)
        self.assertIn(b"content-encoding: gzip", head)
        self.assertEqual(zlib.decompress(data, 31), body)
        self.assertEqual(decoded("gzip", data, len(body)), body)
        for accept in ("zstd", "identity;q=1,gzip;q=0.4", "br;q=0"):
            head, data = response("buffer", accept, body, zstd=False)
            self.assertNotIn(b"content-encoding", head)
            self.assertEqual(data, body)
        head, _ = response("buffer", "zstd, identity;q=0", body, zstd=False)
        self.assertIn(b" 406 ", head)
        noise = random.Random(4).randbytes(50000)
        head, data = response("buffer", "gzip", noise)
        self.assertNotIn(b"content-encoding", head)
        self.assertIn(b"vary: Accept-Encoding", head)
        self.assertEqual(data, noise)

    def test_capacity_errors(self):
        for mode in ("br", "gzip", "deflate", "zstd"):
            body = b"test"*4096
            head, data = response("short", mode, body)
            self.assertNotIn(b"content-encoding", head)
            self.assertEqual(data, body)
            head, _ = response("short", mode+", identity;q=0", body)
            self.assertIn(b" 503 ", head)
            head, wire = response("fail", mode, body, status=3)
            self.assertIn(b"transfer-encoding: chunked", head)
            _, rest = chunk(wire)
            self.assertEqual(rest, b"", "failed stream emitted more chunks")


if __name__ == "__main__":
    unittest.main(verbosity=2)
