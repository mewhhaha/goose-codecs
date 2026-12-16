"""Run original and opt-in Pen exporters against identical disposable assets."""
import gzip
import json
from pathlib import Path
import random
import struct
import subprocess
import tempfile
import time
import unittest
import zipfile

import brotli

from consumer import build, decoded, pen, OUT


class Pen(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with tempfile.TemporaryDirectory() as work:
            build("decode", *pen(Path(work)))

    def export(self, mode, payload, expected):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            site = root / "site"
            site.mkdir()
            (site / "game.tar").write_bytes(payload)
            source = struct.pack("<I", len(payload))
            if len(payload) > 8388608:
                source += payload
            start = time.monotonic()
            result = subprocess.run([OUT / f"pen_{mode}.elf", "--allow-files", root, "--"],
                                    input=source, cwd=root, capture_output=True, timeout=30, check=True)
            elapsed = time.monotonic() - start
            self.assertEqual(json.loads(result.stdout), expected)
            archive = root / "export.zip"
            encoded = archive.read_bytes()
            print(mode, len(payload), "bytes", len(encoded), "ZIP bytes", round(elapsed, 4), "s")
            with zipfile.ZipFile(archive) as z:
                self.assertIsNone(z.testzip())
                self.assertEqual(z.read("game.tar"), payload)
                self.assertEqual(sorted(z.namelist()), sorted(p.name for p in site.iterdir()))
                self.assertEqual(len(z.namelist()), 1 + len(expected))
                for ext in expected:
                    name = "game.tar." + ext
                    data = z.read(name)
                    self.assertEqual(data, (site / name).read_bytes())
                    self.assertLessEqual(len(data)*10, len(payload)*9)
                    self.assertEqual(decoded("gzip" if ext == "gz" else ext, data, len(payload)), payload)
                    if ext == "br":
                        self.assertEqual(brotli.decompress(data), payload)
                    else:
                        self.assertEqual(gzip.decompress(data), payload)
                        self.assertEqual(data[4:8], bytes(4))
                        info = z.getinfo("game.tar")
                        self.assertEqual(info.compress_type, zipfile.ZIP_DEFLATED)
                        offset = info.header_offset
                        name_len, extra_len = struct.unpack_from("<HH", encoded, offset+26)
                        start = offset + 30 + name_len + extra_len
                        raw = encoded[start:start+info.compress_size]
                        self.assertEqual(data[10:-8], raw)
                        self.assertEqual(decoded("raw", raw, len(payload)), payload)
            return encoded

    def test_variants(self):
        for payload, expected in [
            (b"", []), (b"x"*1023, []), (b"a"*1024, ["br", "gz"]),
            (random.Random(120).randbytes(180000), []),
            (b"packed asset game payload "*350000, ["br", "gz"]),
        ]:
            with self.subTest(size=len(payload)):
                self.export("original", payload, expected)
                shared = self.export("shared", payload, expected)
                self.assertEqual(shared, self.export("shared", payload, expected))

    def test_truncated_launcher_input(self):
        with tempfile.TemporaryDirectory() as root:
            (Path(root) / "site").mkdir()
            result = subprocess.run([OUT / "pen_shared.elf", "--allow-files", root, "--"],
                                    input=struct.pack("<I", 9000000) + b"short",
                                    cwd=root, capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 1)
            self.assertFalse(result.stdout)
            self.assertIn(b"could not read game.tar chunk", result.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
