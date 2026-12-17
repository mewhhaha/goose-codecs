"""C30. Same Scriptw JS, request bytes, one executor permit, two clients."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import math
import os
from pathlib import Path
import statistics
import tempfile
import time

from bench_transport import reference, stock
from guest_stream import stage
from test_guest_stream import ALL, broken, cancel, decoded, headers, incremental, part, slow
from test_transport import prerequisites
from test_restored import snapshots

CLIENTS = 2
TURNS = 3
TRIALS = 3


def exchange(ev, port, mode, body):
    start = time.perf_counter()
    with ev.request(port, "bulk", mode, body) as s, ev.response(s) as r:
        headers(r, mode)
        chunks = [part(r)]
        first = time.perf_counter()
        while data := part(r):
            chunks.append(data)
            assert len(chunks) <= 9
    return first-start, time.perf_counter()-start, chunks


def validate(mode, body, samples):
    sizes = set()
    for _, _, chunks in samples:
        assert decoded(mode, chunks, True) == [body]*8+[b""]*(len(chunks)-8)
        sizes.add(sum(map(len, chunks)))
    assert len(sizes) == 1
    return sizes.pop()


def trial(pool, ev, port, mode, body):
    def client():
        return [exchange(ev, port, mode, body) for _ in range(TURNS)]

    start = time.perf_counter()
    futures = [pool.submit(client) for _ in range(CLIENTS)]
    samples = [r for f in futures for r in f.result(timeout=90)]
    return time.perf_counter()-start, samples


def compare(ev, elf, source, body, oracle, *, db=None):
    assert len(body) == 32768
    print("guest and body SHA256", hashlib.sha256(source).hexdigest(),
          hashlib.sha256(body).hexdigest(), "CPUs", sorted(os.sched_getaffinity(0)), flush=True)
    count = (2+CLIENTS*TURNS*TRIALS)*len(ALL)
    candidate = ev.server(elf, b"" if db else source, count, cwd=db)
    with stock(oracle, source, scriptw=True) as ref, candidate as (target, result), \
            ThreadPoolExecutor(CLIENTS) as pool:
        servers = [("stock", ref), ("staged", target)]
        print("side mode first_timer_ms timer_gap_ms timer_B bulk_B MiB/s first_chunk_ms p50_ms p95_ms")
        for mode in ALL:
            runs = {k: [] for k, _ in servers}
            timers = {}
            for name, port in servers:
                validate(mode, body, [exchange(ev, port, mode, body)])
                timers[name] = incremental(ev, port, mode)
            for i in range(TRIALS):
                for name, port in servers[::1 if i % 2 == 0 else -1]:
                    runs[name].append(trial(pool, ev, port, mode, body))
            for name, batches in runs.items():
                samples = [s for _, values in batches for s in values]
                size = validate(mode, body, samples)
                elapsed = statistics.median(t for t, _ in batches)
                mib = len(body)*8*CLIENTS*TURNS/1048576
                first = statistics.median(f*1000 for f, _, _ in samples)
                times = sorted(t*1000 for _, t, _ in samples)
                print(name, mode, *timers[name], size, f"{mib/elapsed:.2f}", f"{first:.2f}",
                      f"{statistics.median(times):.2f}", f"{times[math.ceil(len(times)*.95)-1]:.2f}", flush=True)
        # Untimed contract parity with the stock server after sampling.
        for mode in ALL:
            slow(ev, ref, mode)
            broken(ev, ref, mode)
            cancel(ev, ref, mode)
            incremental(ev, ref, mode)
    stats, = result
    assert stats.parallel and stats.cancelled == 0


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("checkout")
    parser.add_argument("--oracle", type=Path)
    parser.add_argument("--restored", type=Path, metavar="GOOSE_SQLITE")
    args = parser.parse_args()
    if not __debug__:
        raise SystemExit("Python assertions required")
    prerequisites(args.checkout)
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        ev, entry, source = stage(work / "candidate", args.checkout, sqlite=args.restored)
        body = (entry.parent / "dd_web_runtime.js").read_bytes()[:32768]

        def run(elf):
            oracle = reference(work / "reference", args.oracle)
            if args.restored:
                snapshots(ev, entry.parent, oracle, work)
                compare(ev, elf, source.replace(b"fallback", b"first-version"), body, oracle,
                        db=work / "first-version")
            else:
                compare(ev, elf, source, body, oracle)

        ev.audit(entry, run, large_host=True)
