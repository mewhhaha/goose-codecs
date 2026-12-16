"""Compare two-lane Scriptw delivery with the independent DD codec executable."""
import concurrent.futures
import os
from pathlib import Path
import statistics
import struct
import subprocess
import sys
import tempfile
import time

from consumer import ROOT
from test_dd import chunk
from test_workers import case, frame, stock, verify, SEP
from worker_host import stage

ROUNDS = 16
KINDS = {"br": 1, "zstd": 2, "gzip": 3, "deflate": 4}


def measure(fn, check):
    samples = []
    for _ in range(3):
        start = time.perf_counter()
        wire = fn()
        samples.append(time.perf_counter()-start)
        check(wire)
    return statistics.median(samples)


def oracle(exe, mode, data, rounds, stream):
    return subprocess.check_output([exe, str(KINDS[mode]), str(rounds), str(stream)],
                                   input=data, timeout=15)


def split(wire):
    parts = []
    while wire:
        n, = struct.unpack_from("<I", wire)
        assert 0 < n <= 61440 and len(wire) >= n+4
        parts.append(wire[4:4+n])
        wire = wire[4+n:]
    return parts


def encoded(wire, path):
    data = wire.split(SEP, 1)[1]
    if path == "buffer":
        return [data]
    parts = []
    while data != b"0\r\n\r\n":
        part, data = chunk(data)
        parts.append(part)
    return parts


def compare(pool, exe, path, mode, data, threads):
    stream = int(path == "stream")
    control = case(path, mode, data, mode)
    coded = encoded(control[1], path)
    ref = oracle(exe, mode, data, 1, stream)
    parts = split(ref)
    expected = [data]
    if stream:
        expected = [data[:1], data[1:258], data[258:33026], data[33026:33029], data[33029:], b""]
        dropped = split(oracle(exe, mode, data, 1, 2))
        assert dropped == parts[:1] and stock(mode, dropped, False) == [data[:1]]
    for seq in (parts, coded):
        assert stock(mode, seq) == expected
    rates = []
    for lanes in (1, 2):
        packet = frame([control[0]]*lanes, ROUNDS)
        seconds = measure(lambda: subprocess.check_output([pool], input=packet, timeout=30),
                          lambda wire: verify(wire, [control]*lanes, ROUNDS))
        rates.append(len(data)*lanes*ROUNDS/1048576/seconds)

    def reference():
        futures = [threads.submit(oracle, exe, mode, data, ROUNDS, stream) for _ in range(2)]
        return [f.result() for f in futures]

    def check(results):
        assert results == [ref*ROUNDS]*2

    seconds = measure(reference, check)
    rates.append(len(data)*2*ROUNDS/1048576/seconds)
    print(path, mode, sum(map(len, coded)), sum(map(len, parts)),
          *(f"{r:.2f}" for r in rates), flush=True)


def bench(work, checkout):
    _, single, control = stage(work / "serial")
    subprocess.run([sys.executable, "tests/audit.py", single, control], cwd=ROOT,
                   timeout=200, check=True)
    audit, source, _ = stage(work / "workers", checkout)
    src = source.parent
    jobs = [("buffer", (src / "dd_web_runtime.js").read_bytes()[:49152]),
            ("stream", (src.parent / "wpt/expectations.json").read_bytes()[:49152])]

    def exercise(pool):
        # Start this outside both completed build audits. Never link the
        # reference into the process workers or invoke it from the candidate.
        exe = work / "dd-reference"
        subprocess.run(["cc", "-std=c11", "-Wall", "-Werror", "-O2", "-I",
                        src.parent / "host/native", ROOT / "tests/dd_oracle.c",
                        "-lbrotlienc", "-lzstd", "-lz", "-o", exe], timeout=30, check=True)
        print("CPU set", sorted(os.sched_getaffinity(0)), os.environ.get("GOOSE_OPT", "-O2"))
        print("path codec candidate_B oracle_B one_MiB/s two_MiB/s oracle_pair_MiB/s")
        with concurrent.futures.ThreadPoolExecutor(2) as threads:
            for path, data in jobs:
                assert len(data) == 49152
                for mode in KINDS:
                    compare(pool, exe, path, mode, data, threads)

    audit.audit(source, exercise)


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit("run with assertions enabled and a goose-linux checkout")
    with tempfile.TemporaryDirectory() as tmp:
        bench(Path(tmp), sys.argv[1])
