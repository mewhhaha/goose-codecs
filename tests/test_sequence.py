"""Independent RFC 8878 frame sequence, history and resource checks."""
import io
import random
import subprocess
import tempfile
from pathlib import Path
import unittest

import zstandard as z

from test_decode import CLI, ROOT, decode
from test_zstd import MAGIC, block

MIB = 1 << 20


def stock(wire):
    with z.ZstdDecompressor(max_window_size=64*MIB).stream_reader(
            io.BytesIO(wire), read_across_frames=True) as reader:
        return reader.read()


def sequence(wire, size, *, frames=32, window=16*MIB, chunk=32768, room=32768, cap=None, rc=0, cancel=None):
    cmd = [CLI, "zstd-sequence", str(len(wire) if cap is None else cap), str(size),
           str(frames), str(window), str(chunk), str(room)]
    if cancel is not None:
        cmd.append(str(cancel))
    p = subprocess.run(cmd, input=wire, capture_output=True, timeout=25)
    if p.returncode != rc or len(p.stdout) > size:
        raise AssertionError((len(wire), len(p.stdout), rc, p.returncode, p.stderr[:160]))
    return p.stdout


def metadata(data, tag=0):
    return (0x184d2a50+tag).to_bytes(4, "little")+len(data).to_bytes(4, "little")+data


def match(distance, length=3):
    # One sequence, length 3 through 34, no literals. All three FSE tables are RLE.
    # In this range offset_value = distance + 3. The high bit terminates
    # the reversed bit stream. Its lower bits are the offset extra bits.
    value = distance+3
    width = value.bit_length()-1
    body = bytes((0, 1, 0x54, 0, width, length-3))+value.to_bytes(width//8+1, "little")
    return block(2, len(body), body)


class Sequence(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if (z.__version__, z.ZSTD_VERSION) != ("0.25.0", (1, 5, 7)):
            raise AssertionError("unexpected oracle")
        subprocess.run(["./build.sh", "decode"], cwd=ROOT, timeout=180, check=True)

    def test_mix(self):
        rng = random.Random(1219)
        frames = []
        expected = bytearray()
        for i in range(16):
            plain = rng.choice([b"", b"message"*987, rng.randbytes(4999), (ROOT/"SPEC.md").read_bytes()])
            expected += plain
            c = z.ZstdCompressor(level=(i % 7)+1, write_content_size=bool(i&1), write_checksum=bool(i&2))
            frames.extend([metadata(rng.randbytes(i*31), i), c.compress(plain)])
        wire = b"".join(frames)
        self.assertEqual(stock(wire), expected)
        for chunk, room in [(1, 4093), (8192, 1), (32768, 32768)]:
            self.assertEqual(sequence(wire, len(expected), chunk=chunk, room=room), expected)
        self.assertEqual(sequence(wire, len(expected), frames=33), expected)
        sequence(wire, len(expected), frames=31, rc=7)
        sequence(wire, len(expected)-1, rc=7)
        sequence(wire, len(expected), cap=len(wire)-1, chunk=1, rc=7)

    def test_wide_reference(self):
        # Require a real 9 MiB lookback. A reader silently clamping a larger
        # advertised window to its original 8 MiB cannot recover the suffix.
        n = 9*MIB
        blocks = block(0, 3, b"ABC", False)+block(1, 131069, b"0", False)
        blocks += block(1, 131072, b"0", False)*(n//131072-1)
        wire = MAGIC+b"\x00\x70"+blocks+match(n)
        expected = b"ABC"+b"0"*(n-3)+b"ABC"
        self.assertEqual(stock(wire), expected)
        self.assertEqual(sequence(wire, n+3, chunk=5, frames=1), expected)
        decode("zstd", wire, n+3, 7)
        sequence(wire, n+3, window=16*MIB-1, rc=7)
        empty = MAGIC+b"\x00\x80"+block(0, 0, b"")
        self.assertEqual(sequence(empty, 0, window=64*MIB), stock(empty))
        sequence(empty, 0, window=64*MIB+1, rc=9)
        sequence(MAGIC+b"\x00\x81", 0, window=64*MIB, rc=7)
        sequence(empty, 0, frames=65537, rc=9)
        sequence(empty, 0, frames=0, rc=9)

    def test_history_wrap_and_overlap(self):
        # Fill a minimum window, then wrap its write cursor. Read across
        # the physical split and into newly generated overlapping output.
        rng = random.Random(8878)
        for crossing in [1, 13, 501, 1023]:
            prefix = rng.randbytes(1024+crossing)
            blocks = block(0, 1024, prefix[:1024], False)
            blocks += block(0, crossing, prefix[1024:], False)
            for off in [1, 2, 3, 7, 15, 17, 31, 97, crossing+1, 1023, 1024]:
                wire = MAGIC+b"\0\0"+blocks+match(off, 33)
                plain = prefix+(prefix[-off:]*33)[:33]
                self.assertEqual(stock(wire), plain)
                self.assertEqual(sequence(wire, len(plain), chunk=7, room=9), plain)

    def test_backpressure(self):
        wire = metadata(b"skip")+z.ZstdCompressor(write_checksum=False).compress(b"hello")
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "zstd_pause.goose"
            source.write_bytes((ROOT / "tests" / source.name).read_bytes())
            (Path(tmp) / "codecs").symlink_to(ROOT / "src/codecs")
            subprocess.run(["./build.sh", source], cwd=ROOT, check=True, timeout=180)
            actual = subprocess.check_output([ROOT / "build/zstd_pause.elf"], input=wire, timeout=3)
            self.assertEqual(actual, stock(wire))

    def test_no_table_reuse_between_frames(self):
        # Make each frame's match valid in its own history. Only the
        # second frame's lack of entropy tables invalidates the stream.
        prefix = MAGIC+b"\0\0"+block(0, 5, b"ABCDE", False)
        repeat = block(2, 4, bytes((0, 1, 0xfc, 8)))
        first = prefix+match(5)
        ok = first+first
        self.assertEqual(sequence(ok, 16), stock(ok))
        bad = first+prefix+repeat
        with self.assertRaises(z.ZstdError):
            stock(bad)
        sequence(bad, 16, rc=2)

    def test_boundary(self):
        # The second frame must not reuse the previous output, tables or
        # checksum. A legal prefix cannot rescue a broken final frame.
        c = z.ZstdCompressor(write_checksum=True)
        first = c.compress(b"abcd"*131072)
        tail = c.compress(b"xyz")
        wire = first+tail
        budget = 524291
        self.assertEqual(sequence(wire, budget, chunk=len(first)), stock(wire))
        decode("zstd", wire, budget, 4)
        for i in range(1, len(tail)):
            sequence(first+tail[:i], budget, chunk=1, rc=8)
        sequence(wire[:-1]+bytes([wire[-1]^1]), budget, rc=3)
        sequence(first+MAGIC+b"\0\x58"+match(8192), budget, rc=2)
        sequence(first+b"extra", budget, rc=1)
        sequence(first+MAGIC+b"\x21", budget, rc=5)
        self.assertEqual(sequence(wire, budget, room=5, cancel=1, rc=10), b"abcda")
        sequence(first+metadata(b"abc")[:-1], budget, cap=2*MIB, rc=8)
        sequence(first+metadata(b"abc")[:-1], budget, rc=7)
        self.assertEqual(sequence(metadata(bytes(300000))+tail, 3, chunk=199), b"xyz")


if __name__ == "__main__":
    unittest.main(verbosity=2)
