"""DD HTTP entry and direct Zstandard filter. Record medians, never gate on time."""
import itertools
import os
from pathlib import Path
import statistics
import subprocess
import tempfile
import time

import zstandard as z

from consumer import build, dd, OUT
from test_dd import chunk, response


def median(fn, expected):
    samples = []
    for _ in range(7):
        start = time.perf_counter()
        result = fn()
        samples.append(time.perf_counter()-start)
        if result != expected:
            raise AssertionError("non-reproducible response")
    return statistics.median(samples)


def payload(path, data):
    head, wire = response(path, "zstd", data)
    if b"content-encoding: zstd" not in head:
        raise AssertionError(head)
    if path == "buffer":
        return wire
    parts = []
    while wire != b"0\r\n\r\n":
        part, wire = chunk(wire)
        parts.append(part)
    return b"".join(parts)


def stock(path, data):
    c = z.ZstdCompressor(level=2, write_checksum=True, write_content_size=False).compressobj()
    if path == "buffer":
        return c.compress(data)+c.flush()
    result = bytearray()
    at = 0
    for n in itertools.cycle([1, 257, 32768, 3, 65537, 8191]):
        result += c.compress(data[at:at+n])
        result += c.flush(z.COMPRESSOBJ_FLUSH_BLOCK)
        at += n
        if at >= len(data):
            break
    return bytes(result)+c.flush()


def bench(name, path, data):
    wire = payload(path, data)
    ref = stock(path, data)
    for frame in (wire, ref):
        d = z.ZstdDecompressor().decompressobj()
        if d.decompress(frame) != data or not d.eof or d.unused_data:
            raise AssertionError("incomplete Zstandard frame")
    size = len(data)/(1024*1024)
    encode = median(lambda: payload(path, data), wire)
    oracle = median(lambda: stock(path, data), ref)
    print(name, path, "bytes", len(data), "wire", len(wire), "stock", len(ref),
          "DD MiB/s", round(size/encode, 2), "in-process stock", round(size/oracle, 2))
    for reader in [OUT / "decode.elf"] + ([Path(os.environ["BASELINE"])] if "BASELINE" in os.environ else []):
        for label, frame in [("DD", wire), ("stock", ref)]:
            def read():
                return subprocess.check_output([reader, "zstd", str(len(frame)), str(len(data))],
                                               input=frame, timeout=10)
            duration = median(read, data)
            print(" ", reader.name, label, "decode MiB/s", round(size/duration, 2))


if __name__ == "__main__":
    if (z.__version__, z.ZSTD_VERSION) != ("0.25.0", (1, 5, 7)):
        raise SystemExit("unexpected stock oracle")
    with tempfile.TemporaryDirectory() as tmp:
        entry = dd(Path(tmp))
        build("decode", entry)
        src = entry.parent
        bench("runtime-js", "buffer", (src / "dd_web_runtime.js").read_bytes())
        bench("wpt-json", "stream", (src.parent / "wpt/expectations.json").read_bytes())
        bench("repeated-js", "stream", (src / "dd_web_runtime.js").read_bytes()*9)
