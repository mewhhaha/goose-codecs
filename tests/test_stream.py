"""Decode the native programs' actual wire bytes with independent decoders."""

import hashlib
import random
import shutil
import struct
import subprocess
import tempfile
import unittest
import zlib
from pathlib import Path

import brotli
import zstandard

from test_decode import decode

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "build"
RAW, BR, ZSTD, GZIP, ZLIB = 0, 1, 2, 3, 4
MODES = {"zstd": ZSTD, "br": BR, "raw": RAW, "gzip": GZIP, "zlib": ZLIB}
WINDOWS = {RAW: -15, GZIP: 31, ZLIB: 15}


def decoder(kind):
    if kind == ZSTD:
        if zstandard.ZSTD_VERSION != (1, 5, 7):
            raise AssertionError(f"expected stock Zstd 1.5.7, got {zstandard.ZSTD_VERSION}")
        return zstandard.ZstdDecompressor().decompressobj()
    if kind == BR:
        return brotli.Decompressor()
    return zlib.decompressobj(WINDOWS[kind])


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
        subprocess.run(["./build.sh", "encode", "frames", "decode"], cwd=ROOT, check=True, timeout=180)

    def verify(self, kind, level, ops):
        replies = calls(kind, level, ops)
        expected = bytearray()
        decoded = bytearray()
        reader = decoder(kind)
        for (op, chunk), (status, data) in zip(ops, replies):
            self.assertEqual(status, 0)
            expected.extend(chunk)
            if kind == BR:
                decoded.extend(reader.process(data))
                # The decoder can retain decoded bytes in its ring. Drain
                # with zero additional input before checking a sync point.
                while not reader.is_finished():
                    more = reader.process(b"")
                    if not more:
                        break
                    decoded.extend(more)
                self.assertEqual(reader.is_finished(), op == b"E")
            else:
                decoded.extend(reader.decompress(data))
                self.assertFalse(reader.unused_data or reader.unconsumed_tail)
                self.assertEqual(reader.eof, op == b"E")
            if op in (b"F", b"E"):
                self.assertEqual(decoded, expected)

        return replies

    def test_greedy_chain_and_window(self):
        # Build distinct three-byte keys in bucket zero by inverting the
        # multiplicative hash. Exercise both sides of each probe budget.
        inverse = pow(2654435761, -1, 1 << 32)
        bucket = {}
        for low in range(1 << 17):
            key = (low * inverse) % (1 << 32)
            if key < 1 << 24:
                bucket[key >> 16] = key.to_bytes(3, "big")
            if len(bucket) == 34:
                break
        self.assertEqual(len(bucket), 34)
        marker, *chain = bucket.values()
        anchor = marker + b"repeated anchor" * 7
        ops = []
        for depth in (4, 8, 32):
            for links in (depth - 1, depth, depth + 1):
                collisions = b"|".join(chain[:links])
                ops.extend([(b"P", anchor + collisions), (b"P", anchor), (b"F", b"")])
        noise = random.Random(491).randbytes(32507)
        for distance in (32505, 32506, 32507):
            data = anchor + noise[len(anchor):distance] + anchor
            for i in range(0, len(data), 4093):
                ops.append((b"P", data[i:i+4093]))
            ops.append((b"F", b""))
        ops.append((b"E", b""))
        # df9b396 output includes segment lengths. A shifted flush is observable.
        for level, reference in enumerate((
            "cd527b34899d4c6c43dcf30c008cd1771f2045386d07c6cc9e02dc873b9985f9",
            "7005b45b8515b916eca77a2e39cad1b295a0f1a6b34b6ccfd281b8ad00e1926e",
            "f507a3e550487e3bdcf8c9aea0f5dac6f2ef22f76c30fdd4acca2b8542bb5862",
        ), start=1):
            replies = self.verify(GZIP, level, ops)
            frames = b"".join(struct.pack("<I", len(b)) + b for _, b in replies)
            self.assertEqual(hashlib.sha256(frames).hexdigest(), reference)

    def test_dd_flush_neighbors(self):
        # C60, including every push length. Vary distance through the
        # greedy window cutoff and the owner's 32 KiB step. Split each
        # block across pushes and require an independently visible flush.
        digest = hashlib.sha256()
        for width in (32505,32506,32507,32767,32768,32769):
            rng = random.Random(width)
            block = rng.randbytes(width)
            ops = []
            for n in range(8):
                data = block if n < 4 else block[:width//2]+b"TEST"*(width//8)
                data += block[len(data):]
                cut = (1, width//2, width-1, width)[n%4]
                ops.extend([(b"P",data[:cut]),(b"P",data[cut:]),(b"F",b"")])
            ops.append((b"E",b""))
            for _,data in self.verify(GZIP,2,ops):
                digest.update(struct.pack("<I",len(data)))
                digest.update(data)
        self.assertEqual(digest.hexdigest(),"b503351106d97556c0287ecd16a65ce2f603c0720380d8f03cb686a0eacc187e")

    def test_literal_pairs(self):
        # The second fast probe can depend on the very first insertion.
        # Move immediate repetition across both parities, the lookahead
        # minimum, a full token buffer and the end of the rolling window.
        rng = random.Random(4809)
        ops = []
        for n in (0,1,2,3,259,260,261,262,263,16382,16383,16384,16385,
                  32766,32767,32768,32769):
            prefix = rng.randbytes(n)
            for value in (b"\x00", b"\xff", b"X"):
                ops.extend([(b"P", prefix+value*2), (b"P", value),
                            (b"P", value*259+prefix[-13:]), (b"F", b"")])
        ops.append((b"E",b""))
        digest = hashlib.sha256()
        for level in (1,2,3):
            for _,data in self.verify(GZIP,level,ops):
                digest.update(struct.pack("<I",len(data)))
                digest.update(data)
        # 578d707 including the length and content of every emitted piece.
        self.assertEqual(digest.hexdigest(),"6ec72ac64c470e710d7d6f4629063c101d10930d201c6ed58bb5447f86469efc")

    def test_dense_tree_ties(self):
        # Exercise both sides of the histogram cutoffs and a nonuniform
        # alphabet that selects dynamic coding. Preserve each frame length.
        rng = random.Random(938)
        ops = []
        for alphabet in (94,95,96,97,128,192,256):
            for count in (12,64):
                values = list(range(alphabet))*count
                rng.shuffle(values)
                ops.extend([(b"P",bytes(values)),(b"F",b"")])
        ops.append((b"E",b""))
        digest = hashlib.sha256()
        for level in (1,2,3,6,9):
            for _,data in self.verify(GZIP,level,ops):
                digest.update(struct.pack("<I",len(data)))
                digest.update(data)
        # 9f9678e, including every push/flush boundary.
        self.assertEqual(digest.hexdigest(),"56a0b1edebbc7ec10686b5aadabe8079837f988fd7bf08883b261c78511e7327")

    def test_filter_wrap_and_aliases(self):
        # The coarse table retains only 18 prefix bits and eight page
        # bits. Force aliasing, distance 32506 at a bucket edge and
        # wraparound. Fragment the target inside its first three bytes.
        rng = random.Random(119)
        target = b"\x01\x7f\x12" + rng.randbytes(142)
        alias = b"\xfd" + target[1:3]
        ops = []
        end = 0
        for offset in (0, 254, 255, 256, 32767, 65535):
            padding = (offset-end) % 65536
            ops.append((b"P", rng.randbytes(padding)+target))
            ops.append((b"P", rng.randbytes(32506-len(target)-3)+alias))
            ops.extend([(b"P",target[:2]),(b"P",target[2:]),(b"F",b"")])
            end += padding + 32506 + len(target)
        ops.append((b"E",b""))
        digest = hashlib.sha256()
        for level in (1,2,3,6):
            for _,data in self.verify(GZIP,level,ops):
                digest.update(struct.pack("<I",len(data)))
                digest.update(data)
        # 9f9678e, including every push/flush boundary.
        self.assertEqual(digest.hexdigest(),"38fc0e3282e600fbc6d050f3e055f208794e89fe5de1464e3bdbb78f88e33c01")

    def test_history_rebase(self):
        # Cross two origin resets. Alternate fresh data with references
        # on both sides of the oldest legal position. Vary chunk edges
        # independently of slides, sync points and lazy match decisions.
        rng = random.Random(489)
        history = bytearray(rng.randbytes(32768))
        for i in range(70):
            distance = 32505 + i%3
            history.extend(history[-distance:][:12001])
            history.extend(rng.randbytes(16383))
            history.extend(b"abcde"*877)
        ops = []
        at = 0
        while at < len(history):
            size = rng.choice((17, 4093, 16384, 32749, 65521))
            ops.append((b"P", history[at:at+size]))
            at += size
            if rng.randrange(8) == 0:
                ops.append((b"F", b""))
        ops.append((b"E", b""))
        digest = hashlib.sha256()
        for level in (1, 2, 3, 4, 6, 9):
            for _, data in self.verify(GZIP, level, ops):
                digest.update(struct.pack("<I", len(data)))
                digest.update(data)
        # 34e1326, including all push, flush and finish boundaries.
        self.assertEqual(digest.hexdigest(), "2ed3fd303416d88b87d8475f9b76a71c22c32b1dca0a8c58248c6121c6fd35f3")

    def test_standard_check_values(self):
        data = b"123456789"
        for kind in MODES.values():
            self.verify(kind, 2, [(b"P", bytes([b])) for b in data] + [(b"E", b"")])
        gzip = subprocess.check_output([OUT / "encode.elf", "gzip"], input=data)
        self.assertEqual(gzip[:10], bytes.fromhex("1f 8b 08 00 00 00 00 00 00 ff"))
        self.assertEqual(gzip[-8:], struct.pack("<II", 0xcbf43926, 9))
        z = subprocess.check_output([OUT / "encode.elf", "zlib"], input=data)
        self.assertEqual(int.from_bytes(z[:2], "big") % 31, 0)
        self.assertEqual(z[-4:], bytes.fromhex("09 1e 01 de"))

    def test_brotli_aligned_flush(self):
        # Each stored block ends on a byte boundary. No padding metadata
        # is needed, even when the next operation is another flush.
        first, tail = b"first\n", "second 猫\n".encode()
        ops = [(b"P", first), (b"F", b""), (b"F", b""), (b"P", tail), (b"F", b""), (b"E", b"")]
        self.verify(BR, 2, ops)
        frames = calls(BR, 2, ops)
        self.assertEqual([len(data) for _, data in frames], [0, 9, 0, 0, 14, 1])
        wire = b"".join(data for _, data in frames)
        self.assertEqual(decode("br", wire, 17, chunk=1, room=1), first+tail)

    def test_brotli_cross_flush_window(self):
        # A stored block is valid history. 2^16 - 16 is the largest
        # permitted backward reference for this window, inclusive.
        for n in (49152, 65519, 65520, 65521, 65536):
            with self.subTest(distance=n):
                data = random.Random(99).randbytes(n)
                ops = [(b"P", data), (b"F", b""), (b"P", data), (b"F", b""), (b"E", b"")]
                self.verify(BR, 2, ops)
                frames = calls(BR, 2, ops)
                wire = b"".join(part for _, part in frames)
                self.assertEqual(decode("br", wire, n*2, chunk=31, room=97), data*2)
                second = len(frames[2][1])+len(frames[3][1])
                if n <= 65520:
                    self.assertLess(second, n//10)
                else:
                    self.assertGreater(second, n*9//10)
        # Force the match to cross the end of history, then overlap the
        # current slice. Interleave tiny stored blocks and wrap the ring.
        pattern = bytes(range(251))
        ops = []
        for _ in range(12):
            for data in (pattern, pattern*93, b"x", b"odd", pattern*127):
                ops.extend([(b"P", data), (b"F", b"")])
        self.verify(BR, 2, ops+[(b"E", b"")])

    def test_brotli_long_copies(self):
        # Cover the four long copy codes, their boundaries and a complete
        # 65536-byte meta-block match, whose length does not fit a u16.
        for length in (325, 326, 581, 582, 1093, 1094, 2117, 2118, 65535, 65536):
            with self.subTest(length=length):
                prefix = b"x"*32
                ops = [(b"P", prefix), (b"F", b""), (b"P", b"x"*length), (b"E", b"")]
                self.verify(BR, 2, ops)
                wire = b"".join(part for _, part in calls(BR, 2, ops))
                self.assertEqual(decode("br", wire, length+32, chunk=1, room=3),
                                 prefix+b"x"*length)
                self.assertLess(len(wire), 128)

    def test_zstd_frame(self):
        # First store noise verbatim. The second block can only be small
        # if the encoder keeps history across an explicit flush.
        noise = random.Random(1).randbytes(32768)
        ops = [(b"P", noise), (b"F", b""), (b"P", noise), (b"F", b""),
               (b"P", b"x"*8000), (b"E", b"")]
        for level in (1, 2, 3):
            self.verify(ZSTD, level, ops)
            frame = b"".join(d for _, d in calls(ZSTD, level, ops))
            self.assertEqual(frame[:6], bytes.fromhex("28 b5 2f fd 04 38"))
            pos = 6
            for index, kind in enumerate([0, 2, 1]):  # raw, compressed, RLE
                h = int.from_bytes(frame[pos:pos+3], "little")
                self.assertEqual(h & 1, int(index == 2))
                self.assertEqual((h >> 1) & 3, kind)
                size = h >> 3
                if kind == 2:
                    self.assertLess(size, 64)
                else:
                    self.assertEqual(size, 32768 if kind == 0 else 8000)
                pos += 3 + (1 if kind == 1 else size)
            self.assertEqual(pos + 4, len(frame))
            with self.assertRaises(zstandard.ZstdError):
                decoder(ZSTD).decompress(frame[:-1] + bytes([frame[-1] ^ 1]))
        self.assertEqual(calls(ZSTD, 2, [(b"E", b"")])[0],
                         (0, bytes.fromhex("28 b5 2f fd 04 38 01 00 00 99 e9 d8 51")))

    def test_greedy_chains(self):
        # Distinct prefixes with the same high 15 bits after multiplication.
        # Put the only real match behind different numbers of collisions,
        # including both sides of each greedy level's search budget.
        inverse = pow(2654435761, -1, 2**32)
        keys = {}
        for low in range(1 << 17):
            key = (low*inverse) % 2**32
            if key < 2**24:
                keys[key >> 16] = key.to_bytes(3, "big")
            if len(keys) == 34:
                break
        prefix, *others = keys.values()
        rng = random.Random(913)
        ops = []
        for n in (0, 1, 3, 4, 7, 8, 31, 32, 33):
            target = prefix + rng.randbytes(128)
            chain = b"".join(key + rng.randbytes(5) for key in others[:n])
            ops.extend([(b"P", rng.randbytes(16383-n)), (b"P", target+chain),
                        (b"F", b""), (b"P", target[:2]), (b"P", target[2:]),
                        (b"P", rng.randbytes(261)), (b"F", b"")])
        ops.append((b"E", b""))
        # Generated by the scalar matcher at 8432aab.
        expected = [
            "6b08a81f596bd2879b9941a82eb8e0f1e97a0808fcfe2a46d35eb3f675cb12ce",
            "469d9755e21feea6696e726f05e36b651352f565dd938ee169f2913d25842e8a",
            "e29141b77c9aab30b132f7b2e41ddbb59165676b8859f53b002e26beed6208c9",
        ]
        for level in (1, 2, 3):
            self.verify(GZIP, level, ops)
            # Freeze the pre-batching writer's call boundaries as well as its bytes.
            parts = calls(GZIP, level, ops)
            transcript = b"".join(struct.pack("<iI", rc, len(data))+data for rc, data in parts)
            self.assertEqual(hashlib.sha256(transcript).hexdigest(), expected[level-1])

    def test_writer_initialization(self):
        # Pre-change direct writer at 30e0d32, including emitted chunk lengths.
        part = random.Random(286).randbytes(32768)
        ops = [(b"F",b""), (b"P",part[:1]), (b"P",part[1:]), (b"F",b""),
               (b"P",part[-199:]*161), (b"P",b"a"*35000), (b"F",b""), (b"E",b"")]
        digest = hashlib.sha256()
        for kind in (RAW, ZLIB, GZIP):
            for level in range(-2,10):
                for _, data in self.verify(kind,level,ops):
                    digest.update(struct.pack("<I",len(data)))
                    digest.update(data)
        self.assertEqual(digest.hexdigest(),"2208bfc70b7660df314b3bd693ec48434c01a434ebdcc951ab9af22f6d4ef1c8")

    def test_streams(self):
        random_bytes = random.Random(7).randbytes(135001)
        ops = [(b"F", b""), (b"P", b""), (b"P", b"a"), (b"F", b""), (b"F", b""),
               (b"P", bytes(range(256))*256), (b"P", b"abc"*35000), (b"F", b""),
               (b"P", random_bytes), (b"F", b""), (b"P", b"last\x00"), (b"E", b"")]
        for kind in MODES.values():
            for level in ([2] if kind == BR else [1, 2, 3] if kind == ZSTD else range(-2, 10)):
                with self.subTest(kind=kind, level=level):
                    self.verify(kind, level, ops)

    def test_seeded_segmentation(self):
        # Record the seed in each subtest so a failing stream can be replayed.
        # Produce fragments independently of the block schedule in Goose.
        for seed in range(8):
            rng = random.Random(seed)
            ops = []
            for _ in range(48):
                n = rng.choice([0, 1, rng.randrange(2, 512), rng.randrange(512, 120000)])
                period = rng.choice([1, 37, 512, 8192, max(1, n)])
                pattern = rng.randbytes(period)
                data = (pattern * (1+n//period))[:n]
                ops.append((b"P", data))
                if rng.randrange(3) == 0:
                    ops.append((b"F", b""))
            ops.append((b"E", b""))
            for kind in MODES.values():
                with self.subTest(seed=seed, kind=kind):
                    self.verify(kind, ((1, 2, 3) if kind == ZSTD else (2, 6, 9))[seed % 3], ops)

    def test_block_boundaries(self):
        rng = random.Random(12)
        ops = []
        for n in (1, 15, 16, 17, 127, 258, 32767, 32768, 65535, 65536, 65537, 131072):
            # Trigger compressed and stored blocks in both orders, including
            # transitions out of a partial byte and into a fresh output buffer.
            ops.extend([(b"P", b"z"*n), (b"P", rng.randbytes(n)), (b"F", b""),
                        (b"P", rng.randbytes(n)), (b"P", b"z"*n), (b"F", b"")])
        ops.append((b"E", b""))
        for kind in MODES.values():
            with self.subTest(kind=kind):
                self.verify(kind, 2, ops)

    def test_empty_and_closed(self):
        for kind in MODES.values():
            self.verify(kind, 2, [(b"E", b"")])
            results = calls(kind, 2, [(b"E", b""), (b"E", b""), (b"P", b"late"), (b"F", b"")])
            self.assertEqual(results[1:], [(0, b""), (-9, b""), (-9, b"")])

    def test_invalid_configuration(self):
        for kind, level in [(ZSTD, 0), (ZSTD, 4), (GZIP, 10), (RAW, 12), (ZLIB, 99), (255, 2)]:
            ops = [(b"P", b"bad"), (b"F", b""), (b"E", b"")]
            self.assertEqual(calls(kind, level, ops), [(-9, b"")] * 3)

    def test_cli(self):
        for name, kind in MODES.items():
            for payload in [b"", b"x", random.Random(8).randbytes(65537), b"repeat"*120000]:
                with self.subTest(mode=name, size=len(payload)):
                    compressed = subprocess.check_output([OUT / "encode.elf", name],
                                                         input=payload, timeout=10)
                    decoded = (brotli.decompress(compressed) if kind == BR
                               else decoder(kind).decompress(compressed))
                    self.assertEqual(decoded, payload)
                    if len(payload) > 100000:
                        self.assertLess(len(compressed), len(payload)//10)

    def test_deflate_reset_preserves_dict(self):
        # P2-R18-1 regression: deflate_reset must retain and reseed the preset
        # dictionary so reset-writer output matches a fresh dictionary writer
        # byte-for-byte and decodes with stock zlib(zdict=...).
        driver = """import std;
import os;
import binary;
import codecs.deflate;

fn main() {
    let argv = args();
    assert(argv.len == 3);
    let level, ok1 = parse_int(argv[1]);
    let dict_len, ok2 = parse_int(argv[2]);
    assert(ok1 && ok2 && dict_len > 0);
    var all: u8[>..] = [];
    var chunk: u8[>..] = [];
    while read_stdin(chunk, 32768) {
        all.append(chunk);
        chunk.clear();
    }
    assert(all.len > dict_len);
    let dict = all[..dict_len];
    let payload = all[dict_len..];

    var w = codecdf::deflate_writer_dict(level, dict);
    var warm: u8[>..] = [];
    for i in 70000 { warm.push(((i * 37 + 13) & 255) as! u8); }
    var first: u8[>..] = [];
    assert(codecdf::deflate_write(w, warm, first) == 0);
    assert(codecdf::deflate_close(w, first) == 0);
    codecdf::deflate_reset(w);
    var after_reset: u8[>..] = [];
    assert(codecdf::deflate_write(w, payload, after_reset) == 0);
    assert(codecdf::deflate_close(w, after_reset) == 0);

    var fresh = codecdf::deflate_writer_dict(level, dict);
    var expected: u8[>..] = [];
    assert(codecdf::deflate_write(fresh, payload, expected) == 0);
    assert(codecdf::deflate_close(fresh, expected) == 0);

    assert(after_reset.len == expected.len);
    for i in expected.len { assert(after_reset[i] == expected[i]); }
    write_stdout(after_reset);
}
"""
        with tempfile.TemporaryDirectory() as tmp:
            stage = Path(tmp)
            shutil.copytree(ROOT / "src/codecs", stage / "codecs")
            src = stage / "dict_reset_check.goose"
            src.write_text(driver)
            subprocess.run(["./build.sh", str(src)], cwd=ROOT, check=True, timeout=180)
            exe = OUT / "dict_reset_check.elf"
            phrase = b'{"service":"goose-codecs","preset_dictionary_anchor":"keep-after-reset","seq":42}\n'
            short_dict = phrase * 4
            # >32 KiB dictionary verifies suffix retention across reset.
            long_dict = (b"prefix-dropped-" * 400) + (b"x" * 32000) + phrase * 8
            payload = phrase * 3 + b"tail"
            for level in (1, 2, 6):
                for name, dbytes in (("short", short_dict), ("long", long_dict)):
                    with self.subTest(level=level, dict=name):
                        wire = subprocess.check_output(
                            [exe, str(level), str(len(dbytes))],
                            input=dbytes + payload, timeout=10,
                        )
                        dec = zlib.decompressobj(-15, zdict=dbytes)
                        self.assertEqual(dec.decompress(wire) + dec.flush(), payload)
                        no_dict = zlib.compressobj(level, zlib.DEFLATED, -15)
                        plain_wire = no_dict.compress(payload) + no_dict.flush()
                        self.assertLess(len(wire), len(plain_wire))


if __name__ == "__main__":
    unittest.main(verbosity=2)
