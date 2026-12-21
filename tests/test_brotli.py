"""RFC 7932, WOFF2 and streaming HTTP body gates."""
import hashlib
import random
import shutil
import signal
import struct
import subprocess
import tempfile
import unittest
from pathlib import Path

import brotli
from test_decode import CLI, ROOT, decode

FONT = "https://cdn.jsdelivr.net/npm/@fontsource/inter@5.2.8/files/inter-latin-400-normal.woff2"
SHA = "8909904ab6c872eb994093482a88a28eca2cd95912d7b6fecd72103b0dc07edc"


def stream(font):
    # WOFF2 sections 3 and 4. The input is a digest-pinned single TrueType font.
    if font[:8] != b"wOF2\0\1\0\0":
        raise ValueError("unexpected flavor")
    tables, = struct.unpack_from(">H", font, 12)
    size, = struct.unpack_from(">I", font, 20)
    pos = 48

    def uintbase128():
        nonlocal pos
        n = 0
        for _ in range(5):
            byte = font[pos]
            pos += 1
            n = n * 128 + (byte & 127)
            if byte < 128:
                return n
        raise ValueError("invalid UIntBase128")

    length = 0
    for _ in range(tables):
        flags = font[pos]
        pos += 1
        tag, version = flags & 63, flags >> 6
        if tag == 63:
            pos += 4
        original = uintbase128()
        transformed = version != (3 if tag in (10, 11) else 0)
        length += uintbase128() if transformed else original
    return font[pos:pos+size], length


class Brotli(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        subprocess.run(["./build.sh", "decode"], cwd=ROOT, timeout=180, check=True)
        if brotli.__version__ != "1.2.0":
            raise AssertionError(brotli.__version__)

    def test_woff2(self):
        data = subprocess.check_output(["curl", "-fsSL", "--retry", "3", FONT], timeout=90)
        self.assertEqual(hashlib.sha256(data).hexdigest(), SHA)
        wire, size = stream(data)
        plain = brotli.decompress(wire)
        self.assertEqual(len(plain), size)
        print("Inter WOFF2", len(wire), "compressed bytes,", size, "transformed bytes")
        for chunk, room in [(1, 11), (655, 1), (32768, 32768)]:
            self.assertEqual(decode("br", wire, size, chunk=chunk, room=room), plain)

    def test_windows(self):
        rng = random.Random(891)
        prose = (ROOT / "SPEC.md").read_bytes()
        for w in range(10, 25):
            for quality in (0, 4, 11):
                plain = (prose + rng.randbytes(4097)) * 3
                wire = brotli.compress(plain, quality=quality, lgwin=w)
                with self.subTest(window=w, quality=quality):
                    self.assertEqual(decode("br", wire, len(plain), chunk=7, room=197), plain)
        for data in [b"", b"a", bytes(range(256))*300, rng.randbytes(97000)]:
            self.assertEqual(decode("br", brotli.compress(data), len(data), room=1), data)

    def test_errors(self):
        payload = b"example " * 32768
        wire = brotli.compress(payload)
        decode("br", wire, len(payload)-1, 7)
        decode("br", wire, len(payload), 7, limit=len(wire)-1)
        decode("br", wire, len(payload), 10, cancel=0)
        self.assertEqual(decode("br", wire, len(payload), 10, cancel=1, room=3), b"exa")
        for n in range(len(wire)):
            decode("br", wire[:n], len(payload), 8, chunk=1)
        decode("br", wire+b"x", len(payload), 4, chunk=1)
        for invalid in [b"\x11", b"\xff", b"\x86"]:
            with self.assertRaises(brotli.error):
                brotli.decompress(invalid)
            decode("br", invalid, 100, 2)

    def test_live(self):
        # Feed only the next sync-flushed HTTP body fragment once the
        # preceding prefix has been returned. Never accumulate a whole body.
        with subprocess.Popen([CLI, "br", str(1<<26), str(1<<25), "1", "4096"],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE) as p:
            try:
                c = brotli.Compressor(quality=4, lgwin=20)
                part = bytes(range(256))*256
                for _ in range(512):
                    p.stdin.write(c.process(part)+c.flush())
                    p.stdin.flush()
                    self.assertEqual(p.stdout.read(len(part)), part)
                peak = int(Path(f"/proc/{p.pid}/status").read_text().split("VmHWM:")[1].split()[0])
                print("Brotli decode 32 MiB peak KiB", peak)
                self.assertLess(peak, 24576)
                p.stdin.write(c.finish())
                p.stdin.close()
                self.assertEqual(p.wait(timeout=3), 0)
            finally:
                if p.poll() is None:
                    p.kill()

    def test_output_tail_sentinel(self):
        # P3-R18-1 regression: Brotli short matches (lengths 3..15 at dist >= 8)
        # must never overwrite caller buffer bytes at or past reported `made`.
        driver = """import std;
import os;
import codecs.stream;
import codecs.br.reader;
import codecs.br_decode;

fn main() {
    let argv = args();
    assert(argv.len == 3);
    let chunk, ok1 = parse_int(argv[1]);
    let room, ok2 = parse_int(argv[2]);
    assert(ok1 && ok2 && chunk >= 1 && room >= 1 && room <= 4096);
    var wire: u8[>..] = [];
    var part: u8[>..] = [];
    while read_stdin(part, 32768) {
        wire.append(part);
        part.clear();
    }
    var br = brread::Reader { wire_left: wire.len, room: 1 << 20, .. };
    var out: u8[>..] = [];
    var buf: u8[4096] = [0; 4096];
    var pos: i64 = 0;
    while pos < wire.len {
        let end = min(wire.len, pos + chunk);
        loop {
            for k in 4096 { buf[k] = 0xa5; }
            let used, made, rc = codecs::decode(br, wire[pos..end], buf[..room]);
            assert(rc >= 0 && made >= 0 && made <= room);
            for k in made..4096 { assert(buf[k] == 0xa5); }
            out.append(buf[..made]);
            pos += used;
            if rc != codecs::DRAIN { assert(pos == end); break; }
            assert(used > 0 || made > 0);
        }
    }
    assert(codecs::finish(br) == 0);
    write_stdout(out);
}
"""
        with tempfile.TemporaryDirectory() as tmp:
            stage = Path(tmp)
            shutil.copytree(ROOT / "src/codecs", stage / "codecs")
            src = stage / "br_tail_sentinel_check.goose"
            src.write_text(driver)
            subprocess.run(["./build.sh", str(src)], cwd=ROOT, check=True, timeout=180)
            exe = ROOT / "build/br_tail_sentinel_check.elf"
            base = bytes(range(65, 97))
            for length in (3, 4, 5, 6, 7, 8, 9, 11, 13, 15):
                for dist in (8, 12, 16, 24):
                    if dist < length:
                        continue
                    plain = base[:dist] + base[:length]
                    for quality in (1, 4, 11):
                        wire = brotli.compress(plain, quality=quality)
                        for chunk, room in ((len(wire), 64), (len(wire), 4096), (5, 48)):
                            with self.subTest(length=length, dist=dist, quality=quality, chunk=chunk, room=room):
                                got = subprocess.check_output(
                                    [exe, str(chunk), str(room)],
                                    input=wire, timeout=10,
                                )
                                self.assertEqual(got, plain)


if __name__ == "__main__":
    signal.alarm(180)
    unittest.main(verbosity=2)
