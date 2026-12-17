"""One fresh stream per observation, excluding process and pipe time."""
from hashlib import sha256
import io
import math
import os
from pathlib import Path
import random
import shutil
import statistics
import subprocess
import tarfile
import tempfile
import time
import zlib

import brotli
import zstandard as z

ROOT = Path(__file__).resolve().parents[1]
BASE = "efa669079c1d1f36acf21fbdf92ffa7645c2b466"
N = 262144
CHUNK = 32768
ARMS = ("stock", "before", "candidate")


def build(folder, arm, *, base=BASE):
    stage = folder / arm
    stage.mkdir()
    if arm == "before":
        data = subprocess.check_output(["git", "archive", base+":src", "codecs"], cwd=ROOT)
        with tarfile.open(fileobj=io.BytesIO(data)) as archive:
            archive.extractall(stage, filter="data")
    else:
        shutil.copytree(ROOT / "src/codecs", stage / "codecs")
    driver = stage / "stream_cost.goose"
    shutil.copyfile(Path(__file__).with_suffix(".goose"), driver)
    subprocess.run(["./build.sh", driver], cwd=ROOT, check=True, stdout=subprocess.DEVNULL)
    return Path(shutil.copy(ROOT / "build/stream_cost.elf", stage / "test.elf"))


def reference(direction, kind, data):
    start = time.monotonic_ns()
    result = bytearray()
    if direction == "encode":
        if kind == "gzip":
            writer = zlib.compressobj(2, zlib.DEFLATED, 31)
            push, sync, end = writer.compress, lambda: writer.flush(zlib.Z_SYNC_FLUSH), writer.flush
        elif kind == "br":
            writer = brotli.Compressor(quality=4)
            push, sync, end = writer.process, writer.flush, writer.finish
        else:
            writer = z.ZstdCompressor(level=2).compressobj()
            push, sync, end = writer.compress, lambda: writer.flush(z.COMPRESSOBJ_FLUSH_BLOCK), writer.flush
        for offset in range(0,len(data),CHUNK):
            result.extend(push(data[offset:offset+CHUNK]))
            result.extend(sync())
        result.extend(end())
    else:
        if kind == "br":
            reader = brotli.Decompressor()
            decode = reader.process
        else:
            reader = zlib.decompressobj(31) if kind == "gzip" else z.ZstdDecompressor().decompressobj()
            decode = reader.decompress
        for offset in range(0,len(data),CHUNK):
            result.extend(decode(data[offset:offset+CHUNK]))
        if kind == "br":
            assert reader.is_finished()
        else:
            assert reader.eof and not reader.unused_data
    return time.monotonic_ns()-start, bytes(result)


def case(profile, exes, fixture, data, kind, direction):
    wire = reference("encode",kind,data)[1]
    src = data if direction == "encode" else wire
    times = {key: [] for key in ARMS}
    outputs = {}
    for turn in range(-3,30):
        start = turn % 3
        for arm in ARMS[start:]+ARMS[:start]:
            if arm == "stock":
                ns, result = reference(direction,kind,src)
            else:
                reply = subprocess.run([exes[arm],direction,kind,str(len(src))], input=src,
                                       stdout=subprocess.PIPE, timeout=15, check=True).stdout
                ns, result = int.from_bytes(reply[:8],"little"), reply[8:]
            assert ns > 0 and result == outputs.setdefault(arm,result)
            if turn >= 0:
                times[arm].append(ns)
    assert outputs["before"] == outputs["candidate"]
    for arm in ARMS:
        result = outputs[arm]
        if direction == "encode":
            assert reference("decode",kind,result)[1] == data
        else:
            assert result == data
        values = sorted(times[arm])
        assert len(values)==30
        print(profile, fixture, kind, direction, arm, len(src), len(result),
              int(statistics.median(values)), values[math.ceil(0.95*len(values))-1],
              round(N*len(values)*1e9/sum(values)/1048576,2),
              sha256(src).hexdigest(), sha256(result).hexdigest(),
              sha256(exes[arm].read_bytes()).hexdigest() if arm != "stock" else "-",
              sep="\t",flush=True)


def fixtures():
    pattern = b'{"ok":true,"route":"/api/v1/items","title":"Sample product","id":'
    body = b"".join(pattern+str(i).encode()+b'}\n' for i in range(4096))
    yield "jsonl", body[:N]
    yield "runs", (b"\x00"*4096+b"abc"*4096)*16
    yield "text", (b"customer: ordinary item\n"*12000)[:N]
    yield "random", random.Random(8878).randbytes(N)


if __name__ == "__main__":
    if not __debug__ or (zlib.ZLIB_RUNTIME_VERSION, brotli.__version__, z.__version__, z.ZSTD_VERSION) != (
            "1.3.1", "1.2.0", "0.25.0", (1,5,7)):
        raise SystemExit("requires assertions and the pinned reference libraries")
    print("profile\tfixture\tkind\tdirection\tarm\tinput_bytes\toutput_bytes\tp50_ns\tp95_ns\tMiB_s\tinput_sha256\toutput_sha256\telf_sha256")
    for profile in ("-O0","-O2"):
        os.environ["GOOSE_OPT"] = profile
        with tempfile.TemporaryDirectory() as work:
            binaries = {arm: build(Path(work), arm) for arm in ARMS[1:]}
            for name, payload in fixtures():
                assert len(payload) == N
                for codec in ("gzip","br","zstd"):
                    for op in ("encode","decode"):
                        case(profile,binaries,name,payload,codec,op)
