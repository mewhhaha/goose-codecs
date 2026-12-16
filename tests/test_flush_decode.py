"""Stock encoders vary flush spacing independently of both decoder buffers."""
import random
import subprocess
import unittest

import brotli
import zstandard

from test_decode import ROOT, decode


def encoder(mode, rng, checksum):
    if mode == "br":
        c = brotli.Compressor(quality=rng.choice([0, 1, 4, 7, 9, 11]), lgwin=rng.randrange(10, 25))
        return c.process, c.flush, c.finish
    obj = zstandard.ZstdCompressor(level=rng.choice([-7, 1, 2, 4, 8, 11, 13]),
                                  write_checksum=checksum).compressobj()
    return obj.compress, lambda: obj.flush(zstandard.COMPRESSOBJ_FLUSH_BLOCK), obj.flush


class FlushDecoding(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        subprocess.run(["./build.sh", "decode"], cwd=ROOT, timeout=180, check=True)
        if (brotli.__version__, zstandard.__version__, zstandard.ZSTD_VERSION) != ("1.2.0", "0.25.0", (1, 5, 7)):
            raise AssertionError("unexpected stock versions")

    def test_mixed(self):
        prose = (ROOT / "README.md").read_bytes()
        for mode in ("br", "zstd"):
            for seed in range(921, 1021):
                rng = random.Random(seed)
                push, flush, finish = encoder(mode, rng, bool(seed % 2))
                expected = bytearray()
                wire = bytearray()
                for _ in range(rng.randrange(4, 21)):
                    n = rng.choice([0, 1, 19, 72, 170, 3000, 8192, 32768, 65600])
                    part = rng.choice([bytes(n), rng.randbytes(n), prose, (b"abc"*n)[:n],
                                       bytes(expected[-n:]) if n else b""])
                    wire += push(part)
                    expected += part
                    if rng.randrange(2) == 0:
                        wire += flush()
                wire += finish()
                chunk = rng.choice([1, 37, 73, 311, 12345])
                room = rng.choice([3, 11, 100, 3097])
                with self.subTest(mode=mode, seed=seed, chunk=chunk, room=room):
                    actual = decode(mode, wire, len(expected), chunk=chunk, room=room)
                    self.assertEqual(actual, expected)


if __name__ == "__main__":
    unittest.main(verbosity=2)
