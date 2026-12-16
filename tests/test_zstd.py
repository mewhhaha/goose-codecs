"""RFC 8878 decoder conformance at the native direct-AOT entry."""
import random
import signal
import subprocess
import unittest
from pathlib import Path

import zstandard as z
from test_decode import CLI, ROOT, decode

MAGIC = bytes.fromhex("28 b5 2f fd")


def block(kind, length, payload, last=True):
    return ((length << 3) | (kind << 1) | last).to_bytes(3, "little") + payload


class Zstandard(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if (z.__version__, z.ZSTD_VERSION) != ("0.25.0", (1, 5, 7)):
            raise AssertionError((z.__version__, z.ZSTD_VERSION))
        subprocess.run(["./build.sh", "decode"], cwd=ROOT, timeout=180, check=True)

    def test_stock(self):
        rng = random.Random(8878)
        text = (ROOT / "SPEC.md").read_bytes()
        corpus = [b"", b"a", bytes(range(255)), b"x"*256, b"a"*65536,
                  rng.randbytes(131073), (text + rng.randbytes(8139))*19,
                  b"".join(rng.choice([b"GET", b"Content-Type", b"dd", rng.randbytes(9)])
                           for _ in range(58000))]
        for level in [-5, 1, 2, 3, 6, 9, 15, 19]:
            for known in [True, False]:
                c = z.ZstdCompressor(level=level, write_content_size=known, write_checksum=known)
                for data in corpus:
                    wire = c.compress(data)
                    limit = z.get_frame_parameters(wire).window_size
                    with self.subTest(level=level, known=known, size=len(data)):
                        if limit > 8388608:
                            decode("zstd", wire, len(data), 7)
                        else:
                            got = decode("zstd", wire, len(data), chunk=17, room=711)
                            self.assertEqual(got, data)

    def test_fragmentation(self):
        plain = (ROOT / "SPEC.md").read_bytes()
        wire = z.ZstdCompressor(write_checksum=True).compress(plain)
        for chunk, room in [(1, 64), (511, 1), (32768, 32768)]:
            self.assertEqual(decode("zstd", wire, len(plain), chunk=chunk, room=room), plain)
        # Independent raw + RLE example and the 8-byte content size form.
        wire = MAGIC + b"\xe0" + (30).to_bytes(8, "little")
        wire += block(0, 4, b"test", False) + block(1, 26, b"z")
        self.assertEqual(z.ZstdDecompressor().decompress(wire), b"test"+26*b"z")
        self.assertEqual(decode("zstd", wire, 30, chunk=1, room=1), b"test"+26*b"z")

    def test_errors(self):
        data = b"test"*8192
        wire = z.ZstdCompressor(write_checksum=True).compress(data)
        for n in range(len(wire)):
            decode("zstd", wire[:n], len(data), 8, chunk=1)
        decode("zstd", wire+wire, 2*len(data), 4)
        decode("zstd", wire, len(data), 7, limit=len(wire)-1)
        decode("zstd", wire, len(data)-1, 7)
        decode("zstd", z.ZstdCompressor(write_content_size=False).compress(data), len(data)-1, 7)
        decode("zstd", wire[:-1]+bytes([wire[-1]^1]), len(data), 3)
        decode("zstd", wire, len(data), 10, cancel=0)
        self.assertEqual(decode("zstd", wire, len(data), 10, cancel=1, room=3), b"tes")
        for bad, rc in [(b"\0"*5, 1), (MAGIC+b"\x08", 1), (MAGIC+b"\x21", 5),
                        (MAGIC+b"\x00\x69", 7), (MAGIC+b"\x20\x03"+block(3, 0, b""), 2),
                        (MAGIC+b"\x20\x03"+block(0, 2, b"ab"), 2)]:
            decode("zstd", bad, 500, rc)
        for body in [b"", b"\0\0\0", b"\0\1\xff", b"\0\1\xfc\x01",
                     b"\0\1\0\0", b"\x03\0\0\0", b"\x02\0\0\0", b"\0\1\x54\xff"]:
            bad = MAGIC+b"\x20\x40"+block(2,len(body),body)
            with self.assertRaises(z.ZstdError):
                z.ZstdDecompressor().decompress(bad)
            decode("zstd", bad, 64, 2)

    def test_live(self):
        # The sample train crosses many window wraps. Every tenth record
        # references the same random bytes, beyond the immediately prior block.
        rng = random.Random(51)
        parts = [rng.randbytes(65536) for _ in range(10)]
        with subprocess.Popen([CLI, "zstd", str(1<<26), str(1<<25), "1", "4096"],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE) as p:
            try:
                c = z.ZstdCompressor(level=3, write_checksum=True).compressobj()
                for i in range(512):
                    part = parts[i%10]
                    p.stdin.write(c.compress(part)+c.flush(z.COMPRESSOBJ_FLUSH_BLOCK))
                    p.stdin.flush()
                    self.assertEqual(p.stdout.read(len(part)), part)
                peak = int(Path(f"/proc/{p.pid}/status").read_text().split("VmHWM:")[1].split()[0])
                print("Zstandard decode 32 MiB peak KiB", peak)
                self.assertLess(peak, 24576)
                p.stdin.write(c.flush())
                p.stdin.close()
                self.assertEqual(p.wait(timeout=3), 0)
            finally:
                if p.poll() is None:
                    p.kill()


if __name__ == "__main__":
    signal.alarm(180)
    unittest.main(verbosity=2)
