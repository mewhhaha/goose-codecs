"""C44. HTTPS B12 bytes and disjoint elapsed times on the direct backend."""
import argparse
from hashlib import sha256
import io
import tarfile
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


C59 = "d411cd43dd67203d1082506ceb5a2e69d4bbfaf6"
BEFORE_FILTER = "9f9678eb81e9c57401e4726fcd1deb95fc0b4541"
BEFORE_SLIDE = "34e13266129ea08cb85f74ec1de9fe791c34f098"
BASE = "df9b3967f2e7cbc2e441c75cf3fb056629191ee5"


def baseline(work):
    archive = subprocess.check_output(["git", "archive", BASE+":src", "codecs"], cwd=ROOT)
    with tarfile.open(fileobj=io.BytesIO(archive)) as tar:
        tar.extractall(work, filter="data")
    return work/"codecs"


def build_profile(work, previous):
    work.mkdir()
    src = work/"codecs"
    if previous:
        baseline(work)
    else:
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
    executable = work/"run"
    shutil.copy2(ROOT/"build/profile_gzip.elf", executable)
    return executable


def profile(work, compare):
    runners = {}
    if compare:
        runners[BASE[:7]] = build_profile(work/"prior", True)
    else:
        print("::notice::Prior revision timings NOT RUN. Use --compare with git history.")
    runners["current"] = build_profile(work/"current", False)
    sizes, wire = verify(), expected()
    samples = {name: [] for name in runners}
    header = struct.Struct("<17I5Q")
    warm, trials = (5, 65) if compare else (1, 15)
    for i in range(warm + trials):
        order = list(runners)
        random.Random(i).shuffle(order)
        for name in order:
            data = subprocess.check_output([runners[name]], input=BLOCK, timeout=10)
            assert data[header.size:] == wire
            fields = header.unpack_from(data)
            assert list(fields[:17]) == sizes
            times = fields[17:]
            assert min(times) > 0 and times[0] >= sum(times[1:])
            if i >= warm:
                samples[name].append(times)
    for name, timings in samples.items():
        print(name, f"median ms ({trials} trials after warmup) total match+tokens block fill crc",
              *(round(median(col)/1e6, 3) for col in zip(*timings)))
    if compare:
        total = sum(a[0] < b[0] for a, b in zip(samples["current"], samples[BASE[:7]], strict=True))
        print("lower total time", total, "of", trials)
        wins = sum(a[1] < b[1] for a, b in zip(samples["current"], samples[BASE[:7]], strict=True))
        print("lower match+token time", wins, "of", trials)


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("assertions required")
    parser = argparse.ArgumentParser()
    parser.add_argument("--compare", action="store_true", help="require local git history at "+BASE)
    parser.add_argument("--before-slide", action="store_true", help="compare with "+BEFORE_SLIDE)
    parser.add_argument("--c59",action="store_true",help="compare with "+C59)
    parser.add_argument("--before-filter",action="store_true",help="compare with "+BEFORE_FILTER)
    args = parser.parse_args()
    if args.c59:
        BASE = C59
    if args.before_filter:
        BASE = BEFORE_FILTER
    if args.before_slide:
        BASE = BEFORE_SLIDE
    with tempfile.TemporaryDirectory() as tmp:
        profile(Path(tmp), args.compare or args.before_slide or args.before_filter or args.c59)
