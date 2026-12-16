"""Decode the native programs' actual wire bytes with independent decoders."""

import random
import struct
import subprocess
import unittest
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "build"
RAW, GZIP, ZLIB = 0, 3, 4
MODES = {"raw": RAW, "gzip": GZIP, "zlib": ZLIB}
WINDOWS = {RAW: -15, GZIP: 31, ZLIB: 15}


def calls(kind, level, ops):
    request = bytearray([kind, level + 2])
    for op, data in ops:
        request.extend(struct.pack("<cI", op, len(data)))
        request.extend(data)
    result = subprocess.run([OUT / "frames.elf"], input=request, stdout=subprocess.PIPE,
                            check=True, timeout=10)
    data = result.stdout
    offset = 0
    replies = []
    for _ in ops:
        status, size = struct.unpack_from("<iI", data, offset)
        offset += 8
        replies.append((status, data[offset:offset+size]))
        offset += size
    if offset != len(data):
        raise AssertionError("partial or extra output")
    return replies


class StreamTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        subprocess.run(["./build.sh", "encode", "frames"], cwd=ROOT, check=True, timeout=180)

    def verify(self, kind, level, ops):
        replies = calls(kind, level, ops)
        expected = bytearray()
        decoded = bytearray()
        reader = zlib.decompressobj(WINDOWS[kind])
        for (op, chunk), (status, data) in zip(ops, replies):
            self.assertEqual(status, 0)
            expected.extend(chunk)
            decoded.extend(reader.decompress(data))
            self.assertFalse(reader.unused_data or reader.unconsumed_tail)
            self.assertEqual(reader.eof, op == b"E")
            if op in (b"F", b"E"):
                self.assertEqual(decoded, expected)

    def test_streams(self):
        random_bytes = random.Random(7).randbytes(135001)
        ops = [(b"F", b""), (b"P", b""), (b"P", b"a"), (b"F", b""), (b"F", b""),
               (b"P", bytes(range(256))*256), (b"P", b"abc"*35000), (b"F", b""),
               (b"P", random_bytes), (b"F", b""), (b"P", b"last\x00"), (b"E", b"")]
        for kind in MODES.values():
            for level in range(-2, 10):
                with self.subTest(kind=kind, level=level):
                    self.verify(kind, level, ops)

    def test_empty_and_closed(self):
        for kind in MODES.values():
            self.verify(kind, 2, [(b"E", b"")])
            results = calls(kind, 2, [(b"E", b""), (b"E", b""), (b"P", b"late"), (b"F", b"")])
            self.assertEqual(results[1:], [(0, b""), (-9, b""), (-9, b"")])

    def test_invalid_configuration(self):
        for kind, level in [(GZIP, 10), (RAW, 12), (ZLIB, 99), (255, 2)]:
            ops = [(b"P", b"bad"), (b"F", b""), (b"E", b"")]
            self.assertEqual(calls(kind, level, ops), [(-9, b"")] * 3)

    def test_cli(self):
        for name, kind in MODES.items():
            for payload in [b"", b"x", random.Random(8).randbytes(65537), b"repeat"*120000]:
                with self.subTest(mode=name, size=len(payload)):
                    compressed = subprocess.check_output([OUT / "encode.elf", name],
                                                         input=payload, timeout=10)
                    self.assertEqual(zlib.decompress(compressed, WINDOWS[kind]), payload)
                    if len(payload) > 100000:
                        self.assertLess(len(compressed), len(payload)//10)


if __name__ == "__main__":
    unittest.main(verbosity=2)
