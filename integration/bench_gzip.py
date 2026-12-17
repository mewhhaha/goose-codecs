"""C44. B12 matched workload in the restored public DD event loop."""
from concurrent.futures import ThreadPoolExecutor
import math
from pathlib import Path
from statistics import median
import sys
import tempfile
import time

from test_live_generation import LIVE
from test_native_stream import build_native
from test_restored import snapshots

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/"tests"))
import profile_gzip

ROUNDS = 20


def workers(pid):
    from worker_usage import usage
    return sorted(usage(pid))


def measure(ev, port, pid):
    children = workers(pid)
    assert len(children) == 4
    clocks = [(~p << 3) | 2 for p in [pid, *children]]

    def cpu():
        return sum(time.clock_gettime_ns(c) for c in clocks)

    def sample(mode, wire):
        start = time.perf_counter_ns()
        with ev.request(port, "bulk", mode, ev.BLOCK) as sock, ev.response(sock) as r:
            assert r.chunked and r.getheader("Content-Encoding", "identity") == mode
            data = r.read()
            duration = time.perf_counter_ns() - start
        assert data == wire
        return duration/1e6

    assert ev.BLOCK == profile_gzip.BLOCK
    for clients in (1, 2):
        with ThreadPoolExecutor(clients) as pool:
            for mode, wire in (("identity", ev.BLOCK*8), ("gzip", profile_gzip.expected())):
                costs, elapsed = [], []
                for i in range(ROUNDS+2):
                    begin = cpu()
                    pending = [pool.submit(sample, mode, wire) for _ in range(clients)]
                    times = [future.result() for future in pending]
                    used = (cpu()-begin)/clients/1e6
                    if i >= 2:
                        costs.append(used)
                        elapsed.extend(times)
                assert workers(pid) == children
                tail = sorted(elapsed)[math.ceil(.95*len(elapsed))-1]
                print(mode, clients, len(elapsed), "CPU median, wall median and p95 (ms)",
                      *(round(x, 3) for x in (median(costs), median(elapsed), tail)), flush=True)


def main(linux, sqlite, stock):
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        ev, elf, _ = build_native(work, linux, instrument=lambda _: None, sqlite=sqlite, revision=LIVE)
        snapshots(ev, work/"native/fixture/server", stock, work)
        path = work/"first-version"
        leaders = []
        # Keep the process group alive until all CPU clocks have been sampled.
        count = (ROUNDS+2)*6 + 2
        with ev.server(elf, b"", count, cwd=path, leaders=leaders) as (port, stats):
            assert ev.read(port, "ok") == b"first-version"
            measure(ev, port, leaders[0])
            assert ev.read(port, "ok") == b"first-version"
        assert stats[0].parallel >= 2 and not stats[0].cancelled


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 4:
        raise SystemExit("REQUIRED usage: python3 integration/bench_gzip.py ../goose-linux ../goose-sqlite /path/to/stock/dd_server")
    main(*(Path(p).resolve() for p in sys.argv[1:]))
