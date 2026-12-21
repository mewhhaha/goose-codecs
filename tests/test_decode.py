"""Stock encoders drive the actual bounded AOT decoder."""
import gzip
from pathlib import Path
import random
import shutil
import struct
import subprocess
import tempfile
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

    def test_full_window_short_matches(self):
        # Regression for circular 32 KiB ring history: once the window is full
        # and wpos wraps to 8, short matches (lengths 3..7 and 9..15 at dist>=8)
        # must not overwrite live history bytes at wpos+length..wpos+16 that a
        # subsequent max-distance (dist=32768) match reads.
        def put_bits(buf, state, val, nbits):
            bb, bc = state
            bb |= (val & ((1 << nbits) - 1)) << bc
            bc += nbits
            while bc >= 8:
                buf.append(bb & 0xff)
                bb >>= 8
                bc -= 8
            return bb, bc

        def put_fixed_lit(buf, state, sym):
            if sym <= 143:
                code, nbits = 0x30 + sym, 8
            elif sym <= 255:
                code, nbits = 0x190 + (sym - 144), 9
            elif sym <= 279:
                code, nbits = sym - 256, 7
            else:
                code, nbits = 0xc0 + (sym - 280), 8
            rev = int(f"{code:0{nbits}b}"[::-1], 2)
            return put_bits(buf, state, rev, nbits)

        def put_fixed_match(buf, state, length, dist):
            len_bases = [3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258]
            len_extra = [0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0]
            li = max(i for i, b in enumerate(len_bases) if b <= length)
            state = put_fixed_lit(buf, state, 257 + li)
            if len_extra[li]:
                state = put_bits(buf, state, length - len_bases[li], len_extra[li])
            dist_bases = [1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,
                          1025,1537,2049,3073,4097,6145,8193,12289,16385,24577]
            dist_extra = [0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13]
            di = max(i for i, b in enumerate(dist_bases) if b <= dist)
            drev = int(f"{di:05b}"[::-1], 2)
            state = put_bits(buf, state, drev, 5)
            if dist_extra[di]:
                state = put_bits(buf, state, dist - dist_bases[di], dist_extra[di])
            return state

        rng = random.Random(20261221)
        # Stored 32 KiB block fills the entire ring so wpos wraps cleanly to 0 with full=true.
        seed = rng.randbytes(32768)
        for length in (3, 4, 5, 6, 7, 9, 10, 11, 12, 13, 14, 15):
            for dist in (8, 16):
                if dist < length:
                    continue
                prefix = rng.randbytes(dist)
                # Build raw DEFLATE: non-final stored block (32768B) + final fixed-Huffman block
                # containing `prefix` literals (so wpos=dist), match(length, dist), then
                # match(16, 32768) reading the original bytes immediately after wpos+length!
                raw = bytearray([0x00, 0x00, 0x80, 0xff, 0x7f])
                raw.extend(seed)
                st = (0, 0)
                st = put_bits(raw, st, 1, 1)  # BFINAL=1
                st = put_bits(raw, st, 1, 2)  # BTYPE=01 (fixed Huffman)
                for b in prefix:
                    st = put_fixed_lit(raw, st, b)
                st = put_fixed_match(raw, st, length, dist)
                st = put_fixed_match(raw, st, 16, 32768)
                # Pad with 24 extra literals so inflate_fast runs while ip+16 <= n_in
                for b in b"0123456789abcdefghijklmn":
                    st = put_fixed_lit(raw, st, b)
                st = put_fixed_lit(raw, st, 256)
                if st[1] > 0:
                    raw.append(st[0] & 0xff)
                wire = bytes(raw)
                expected = zlib.decompress(wire, -15)
                with self.subTest(length=length, dist=dist):
                    self.assertEqual(decode("raw", wire, len(expected)), expected)
                    gz = (b"\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\xff" + wire
                          + struct.pack("<II", zlib.crc32(expected) & 0xffffffff, len(expected) & 0xffffffff))
                    self.assertEqual(decode("gzip", gz, len(expected)), expected)

    def test_invalid(self):
        for wire in (b"\x07", b"\x01\x01\x00\xff\xffX", b"\x03\x02\x00"):
            decode("raw", wire, 10, 2)
        decode("zlib", b"\x78\x00", 0, 1)
        decode("zlib", b"\x78\x20", 0, 5)
        decode("gzip", bytes(10), 0, 1)
        decode("unknown", b"abc", 0, 9)

    def test_output_tail_sentinel(self):
        # P3-R18-1 regression: short matches (lengths 3..15 at dist >= 8) with
        # spare capacity in the caller's slice must never modify bytes at or
        # past the reported output count `made`.
        driver = """import std;
import os;
import codecs.stream;
import codecs.decode;
import codecs.br.reader;
import codecs.br_decode;

fn check_decode<T>(d: T&, wire: const u8[:], chunk: i64, room: i64) -> u8[>..] {
    var out: u8[>..] = [];
    var buf: u8[4096] = [0; 4096];
    var pos: i64 = 0;
    while pos < wire.len {
        let end = min(wire.len, pos + chunk);
        loop {
            for k in 4096 { buf[k] = 0xa5; }
            let used, made, rc = codecs::decode(d, wire[pos..end], buf[..room]);
            assert(rc >= 0 && made >= 0 && made <= room);
            for k in made..4096 { assert(buf[k] == 0xa5); }
            out.append(buf[..made]);
            pos += used;
            if rc != codecs::DRAIN { assert(pos == end); break; }
            assert(used > 0 || made > 0);
        }
    }
    assert(codecs::finish(d) == 0);
    return out;
}

fn main() {
    let argv = args();
    assert(argv.len == 4);
    let chunk, ok1 = parse_int(argv[2]);
    let room, ok2 = parse_int(argv[3]);
    assert(ok1 && ok2 && chunk >= 1 && room >= 1 && room <= 4096);
    var wire: u8[>..] = [];
    var part: u8[>..] = [];
    while read_stdin(part, 32768) {
        wire.append(part);
        part.clear();
    }
    if argv[1] == "br" {
        var br = brread::Reader { wire_left: wire.len, room: 1 << 20, .. };
        let plain = check_decode(br, wire, chunk, room);
        write_stdout(plain);
    } else {
        let kind = if argv[1] == "gzip" { codecs::GZIP } else { codecs::RAW };
        var d = codecs::decoder(kind, wire.len, 1 << 20);
        let plain = check_decode(d, wire, chunk, room);
        write_stdout(plain);
    }
}
"""
        with tempfile.TemporaryDirectory() as tmp:
            stage = Path(tmp)
            shutil.copytree(ROOT / "src/codecs", stage / "codecs")
            src = stage / "tail_sentinel_check.goose"
            src.write_text(driver)
            subprocess.run(["./build.sh", str(src)], cwd=ROOT, check=True, timeout=180)
            exe = ROOT / "build/tail_sentinel_check.elf"
            # Hand-encode deterministic RFC 1951 fixed-Huffman blocks: dist
            # literals followed by an exact match(length, dist) + EOB, padded
            # with five explicit empty stored blocks (+25 wire bytes, 0 plain
            # bytes) so inflate_fast_out (in_limit = n_in - 16) is guaranteed
            # to decode the short match and exit right after it with >=16 spare
            # output bytes in buf.
            def put_bits(buf, state, val, nbits):
                bb, bc = state
                bb |= (val & ((1 << nbits) - 1)) << bc
                bc += nbits
                while bc >= 8:
                    buf.append(bb & 0xff)
                    bb >>= 8
                    bc -= 8
                return bb, bc

            def put_fixed_lit(buf, state, sym):
                if sym <= 143:
                    code, nbits = 0x30 + sym, 8
                elif sym <= 255:
                    code, nbits = 0x190 + (sym - 144), 9
                elif sym <= 279:
                    code, nbits = sym - 256, 7
                else:
                    code, nbits = 0xc0 + (sym - 280), 8
                rev = int(f"{code:0{nbits}b}"[::-1], 2)
                return put_bits(buf, state, rev, nbits)

            def put_fixed_match(buf, state, length, dist):
                len_bases = [3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258]
                len_extra = [0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0]
                li = max(i for i, b in enumerate(len_bases) if b <= length)
                state = put_fixed_lit(buf, state, 257 + li)
                if len_extra[li]:
                    state = put_bits(buf, state, length - len_bases[li], len_extra[li])
                dist_bases = [1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,
                              1025,1537,2049,3073,4097,6145,8193,12289,16385,24577]
                dist_extra = [0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13]
                di = max(i for i, b in enumerate(dist_bases) if b <= dist)
                drev = int(f"{di:05b}"[::-1], 2)
                state = put_bits(buf, state, drev, 5)
                if dist_extra[di]:
                    state = put_bits(buf, state, dist - dist_bases[di], dist_extra[di])
                return state

            def build_deterministic_deflate(prefix, length, dist):
                raw = bytearray()
                st = (0, 0)
                st = put_bits(raw, st, 0, 1)  # BFINAL=0
                st = put_bits(raw, st, 1, 2)  # BTYPE=01 (fixed Huffman)
                for b in prefix:
                    st = put_fixed_lit(raw, st, b)
                st = put_fixed_match(raw, st, length, dist)
                st = put_fixed_lit(raw, st, 256)  # EOB
                # Follow immediately with 5 empty stored blocks (first aligns
                # to byte boundary, remaining 4 add 5 bytes each -> >=24 bytes
                # of lookahead after the match with 0 extra plaintext bytes).
                for idx in range(5):
                    st = put_bits(raw, st, 1 if idx == 4 else 0, 1)  # BFINAL
                    st = put_bits(raw, st, 0, 2)  # BTYPE=00 (stored)
                    if st[1] > 0:
                        raw.append(st[0] & 0xff)
                        st = (0, 0)
                    raw.extend(b"\x00\x00\xff\xff")
                return bytes(raw)

            base = bytes(range(65, 97))
            for length in (3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15):
                for dist in (8, 12, 16, 24):
                    if dist < length:
                        continue
                    prefix = base[:dist]
                    plain = prefix + prefix[:length]
                    det_raw = build_deterministic_deflate(prefix, length, dist)
                    self.assertEqual(zlib.decompress(det_raw, -15), plain)
                    det_gz = (b"\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\xff" + det_raw
                              + struct.pack("<II", zlib.crc32(plain) & 0xffffffff, len(plain) & 0xffffffff))
                    self.assertEqual(gzip.decompress(det_gz), plain)
                    for mode, wires in (("raw", (det_raw, stock("raw", plain, level=6))),
                                        ("gzip", (det_gz, stock("gzip", plain, level=6)))):
                        for wire in wires:
                            for chunk, room in ((len(wire), 64), (len(wire), 4096), (7, 48)):
                                with self.subTest(mode=mode, length=length, dist=dist, wire=len(wire), chunk=chunk, room=room):
                                    got = subprocess.check_output(
                                        [exe, mode, str(chunk), str(room)],
                                        input=wire, timeout=10,
                                    )
                                    self.assertEqual(got, plain)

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
