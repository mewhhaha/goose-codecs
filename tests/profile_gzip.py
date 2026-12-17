"""C44. HTTPS B12 bytes and disjoint elapsed times on the direct backend."""
from hashlib import sha256
from pathlib import Path
import random
import shutil
from statistics import median
import struct
import subprocess
import sys
import tempfile
import zlib

from test_stream import calls, GZIP, ROOT

BLOCK = random.Random(42).randbytes(32768)
STOCK = "6d3674ebbbe497907d5e5e0866c58e0dd648154a3a802adf46a67134d3a7cf3a"
OPS = [(b"P", BLOCK), (b"F", b"")]*8 + [(b"E", b"")]


def expected():
    z = zlib.compressobj(2, zlib.DEFLATED, 31)
    wire = b"".join(z.compress(BLOCK) + z.flush(zlib.Z_SYNC_FLUSH) for _ in range(8)) + z.flush()
    assert sha256(wire).hexdigest() == STOCK and wire[9] == 3
    return wire[:9] + b"\xff" + wire[10:]


def verify():
    pieces = []
    decoder = zlib.decompressobj(31)
    plain = bytearray()
    for (op, _), (status, data) in zip(OPS, calls(GZIP, 2, OPS), strict=True):
        assert status == 0
        pieces.append(data)
        plain.extend(decoder.decompress(data))
        assert decoder.eof == (op == b"E") and not decoder.unused_data
        if op == b"F":
            assert data.endswith(b"\0\0\xff\xff") and plain == BLOCK
            plain.clear()
    assert not plain and b"".join(pieces) == expected()
    return [len(piece) for piece in pieces]


def wrap(file, name, args, metric, returns=False):
    text = file.read_text()
    signature, = [s for s in text.splitlines() if s.startswith(f"fn {name}(")]
    # Token capacity can force a complete block during df_compress.
    # Charge that nested work only to the block timer.
    start = "let prior = block_ns;" if name == "df_compress" else ""
    sub = " - (block_ns-prior)" if start else ""
    result = "let value = " if returns else ""
    end = "return value;" if returns else ""
    code = f"""var {metric}_ns: i64 = 0;
{signature}
    {start}
    let tick = clock_ns();
    {result}timed_{name}({args});
    {metric}_ns += clock_ns()-tick{sub};
    {end}
}}
"""
    file.write_text(text.replace(signature, code + signature.replace("fn ", "fn timed_")))


DRIVER = """
import std;
import os;
import binary;
import codecs.stream;
import codecs.deflate;
import codecs.support;

fn main() {
    var input: u8[>..] = [];
    if !read_stdin(input, 32768) || input.len != 32768 { exit(1); }
    var out: u8[>..] = [];
    var meta: u8[>..] = [];
    var encoder = codecs::encoder(codecs::GZIP, 2);
    let start = clock_ns();
    for i in 8 {
        let pos = out.len;
        if codecs::push(encoder, input, out) != 0 { exit(2); }
        let cut = out.len;
        if codecs::flush(encoder, out) != 0 { exit(3); }
        binary::write_u32le(meta, (cut-pos) as u32);
        binary::write_u32le(meta, (out.len-cut) as u32);
    }
    let last = out.len;
    if codecs::finish(encoder, out) != 0 { exit(4); }
    let elapsed = clock_ns()-start;
    binary::write_u32le(meta, (out.len-last) as u32);
    binary::write_u64le(meta, elapsed as u64);
    binary::write_u64le(meta, codecdf::match_ns as u64);
    binary::write_u64le(meta, codecdf::block_ns as u64);
    binary::write_u64le(meta, codecdf::fill_ns as u64);
    binary::write_u64le(meta, codecdf::crc_ns as u64);
    write_stdout(meta);
    write_stdout(out);
}
"""


def profile(work):
    src = work/"codecs"
    shutil.copytree(ROOT/"src/codecs", src)
    df = src/"deflate.goose"
    crc = src/"support.goose"
    for file in df, crc:
        file.write_text(file.read_text().replace("import std;", "import std;\nimport os;"))
    wrap(df, "df_block", "w, out, last", "block")
    wrap(df, "df_compress", "w, out, flush", "match")
    wrap(df, "df_fill", "w, input", "fill", True)
    wrap(crc, "crc32_update", "crc, p", "crc", True)
    driver = work/"profile_gzip.goose"
    driver.write_text(DRIVER)
    subprocess.run([sys.executable, ROOT/"tests/audit.py", "frames", driver], check=True)
    sizes, wire = verify(), expected()
    samples = []
    header = struct.Struct("<17I5Q")
    for _ in range(16):
        data = subprocess.check_output([ROOT/"build/profile_gzip.elf"], input=BLOCK, timeout=10)
        assert data[header.size:] == wire
        fields = header.unpack_from(data)
        assert list(fields[:17]) == sizes
        times = fields[17:]
        assert min(times) > 0 and times[0] >= sum(times[1:])
        samples.append(times)
    print("median ms (15 trials after warmup) total match+tokens block fill crc",
          *(round(median(col)/1e6, 3) for col in zip(*samples[1:])))


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("assertions required")
    with tempfile.TemporaryDirectory() as tmp:
        profile(Path(tmp))
