"""Stock encoders drive the actual bounded AOT decoder."""
import gzip
from pathlib import Path
import random
import struct
import subprocess
import unittest
import zlib

ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / "build/decode.elf"
FORMATS = {"gzip": 31, "raw": -15, "zlib": 15}


def stock(kind, data, level=6, strategy=zlib.Z_DEFAULT_STRATEGY):
    c = zlib.compressobj(level, zlib.DEFLATED, FORMATS[kind], 8, strategy)
    return c.compress(data) + c.flush()


def decode(kind, wire, size, rc=0, *, limit=None, chunk=32768, room=32768, cancel=None):
    cmd = [CLI, kind, str(len(wire) if limit is None else limit), str(size), str(chunk), str(room)]
    if cancel is not None:
        cmd.append(str(cancel))
    p = subprocess.run(cmd, input=wire, capture_output=True, timeout=12)
    if p.returncode != rc or len(p.stdout) > size:
        raise AssertionError((kind, len(wire), size, chunk, room, rc, p.returncode, len(p.stdout), p.stderr[:256]))
    return p.stdout


class Decode(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        subprocess.run(["./build.sh", "decode"], cwd=ROOT, timeout=180, check=True)

    def test_fragmentation(self):
        rng = random.Random(731)
        for mode in FORMATS:
            for level, strategy in [(0, 0), (1, zlib.Z_FIXED), (9, 0)]:
                for n in [0, 1, 258, 32768, 65537, 132717]:
                    plain = (rng.randbytes(n//4) + b"xyzz"*n)[:n]
                    wire = stock(mode, plain, level, strategy)
                    for chunk, room in [(1, 7), (37, 1), (1237, 4095), (32768, 32768)]:
                        with self.subTest(mode=mode, level=level, n=n, chunk=chunk, room=room):
                            self.assertEqual(decode(mode, wire, n, chunk=chunk, room=room), plain)

    def test_stock_block_schedules(self):
        # Replayable combinations of encoder settings and synchronization
        # points. In particular, Z_BLOCK can stop at a partial byte.
        rng = random.Random(11962)
        for case in range(256):
            mode, window = rng.choice(list(FORMATS.items()))
            c = zlib.compressobj(rng.randrange(10), zlib.DEFLATED, window,
                                 rng.randrange(1, 10), rng.randrange(5))
            data = bytearray()
            wire = bytearray()
            for _ in range(rng.randrange(1, 8)):
                part = rng.randbytes(rng.randrange(1, 4000)) * rng.randrange(8)
                data.extend(part)
                wire.extend(c.compress(part))
                sync = rng.choice([zlib.Z_SYNC_FLUSH, zlib.Z_FULL_FLUSH, zlib.Z_BLOCK])
                wire.extend(c.flush(sync))
            wire.extend(c.flush())
            with self.subTest(case=case, mode=mode):
                got = decode(mode, wire, len(data), room=rng.randrange(1, 1024),
                             chunk=rng.randrange(1, 4096))
                self.assertEqual(got, data)

    def test_limits_and_cancel(self):
        data = b"x"*500000
        for mode in FORMATS:
            wire = stock(mode, data)
            decode(mode, wire, len(data)-1, 7, room=79)
            decode(mode, wire, 0, 7)
            decode(mode, wire, len(data), 7, limit=len(wire)-1, chunk=17)
            self.assertEqual(decode(mode, wire, len(data), 10, cancel=0), b"")
            self.assertEqual(decode(mode, wire, len(data), 10, cancel=1, room=3), b"xxx")
            self.assertEqual(decode(mode, wire, len(data), room=1), data)

    def test_frame_end(self):
        for mode in FORMATS:
            wire = stock(mode, b"42"*400)
            for n in range(len(wire)):
                decode(mode, wire[:n], 800, 8)
            for suffix in [b"!", wire]:
                for chunk in [1, 32768]:
                    decode(mode, wire+suffix, 1600, 4, chunk=chunk)
            if mode != "raw":
                for i in range(-8 if mode == "gzip" else -4, 0):
                    bad = bytearray(wire)
                    bad[i] ^= 1
                    decode(mode, bad, 800, 3, chunk=1)

    def test_optional_fields(self):
        plain = b"payload"
        original = gzip.compress(plain, mtime=0)
        header = original[:3]+bytes([31])+original[4:10]
        header += b"\xff\xff"+b"a"*65535 + b"name\0" + b"x"*3000+b"\0"
        framed = header + struct.pack("<H", zlib.crc32(header) & 65535) + original[10:]
        self.assertEqual(gzip.decompress(framed), plain)
        self.assertEqual(decode("gzip", framed, len(plain), chunk=1, room=1), plain)
        corrupt = bytearray(framed)
        corrupt[30] ^= 1
        decode("gzip", corrupt, 7, 1)
        decode("gzip", original[:3]+b"\x20"+original[4:], 7, 1)

    def test_invalid(self):
        for wire in (b"\x07", b"\x01\x01\x00\xff\xffX", b"\x03\x02\x00"):
            decode("raw", wire, 10, 2)
        decode("zlib", b"\x78\x00", 0, 1)
        decode("zlib", b"\x78\x20", 0, 5)
        decode("gzip", bytes(10), 0, 1)
        decode("unknown", b"abc", 0, 9)

    def test_live(self):
        with subprocess.Popen([CLI, "gzip", str(1<<26), str(1<<25), "1", "4096"],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE) as p:
            try:
                c = zlib.compressobj(wbits=31)
                part = bytes(range(256))*256
                for _ in range(512):
                    p.stdin.write(c.compress(part)+c.flush(zlib.Z_SYNC_FLUSH))
                    p.stdin.flush()
                    self.assertEqual(p.stdout.read(len(part)), part)
                peak = int(Path(f"/proc/{p.pid}/status").read_text().split("VmHWM:")[1].split()[0])
                print("gzip decode 32 MiB peak KiB", peak)
                self.assertLess(peak, 24576)
                p.stdin.write(c.flush())
                p.stdin.close()
                self.assertEqual(p.wait(timeout=3), 0)
            finally:
                if p.poll() is None:
                    p.kill()


if __name__ == "__main__":
    import signal
    signal.alarm(120)
    unittest.main(verbosity=2)
