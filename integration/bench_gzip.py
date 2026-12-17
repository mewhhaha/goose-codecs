"""C44/C47. Matched B12 public traffic on restored and native stock DD."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from hashlib import sha256
import math
from pathlib import Path
import shutil
from statistics import median
import sys
import tempfile
import time
import zlib

from test_owner import LINUX
from test_native_stream import build_native
from test_restored import snapshots

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/"tests"))
import profile_gzip

ROUNDS = 20
NATIVE = "66bd5d60e745894054f29821fa8703803c3e8af39f1d7f07f248a19c0edfb619"
CONTROL = "38ab9ebcaff9c8696d4026b0a59167ed4518f2dcd498faa689808e5cb3a86179"
DEADLINE = 3500


def workers(pid):
    from worker_usage import usage
    return sorted(usage(pid))


@contextmanager
def reference(work, native, snapshot):
    if native is None:
        print("::notice::native stock comparison NOT RUN. Supply --native-stock and the B12 oracle.")
        yield []
        return
    # The control generator runs in another Python process. Adapt only
    # this pinned archived helper, after its original backup has completed.
    from event_loop import replace
    assert "test_handoff" not in sys.modules
    helper = work/"linux/integration/test_handoff.py"
    settings = dict(DD_SCRIPTW_NATIVE="required", DD_SCRIPTW_IDLE_MS="0", DD_SCRIPTW_MEMO="0",
                    DD_SCRIPTW_THREADS="1", DD_SCRIPTW_TIMEOUT_MS=str(DEADLINE))
    code = replace(helper.read_text(), CONTROL, NATIVE)
    code = replace(code, '"DD_SCRIPTW_NATIVE": "0"', "**"+repr(settings))
    helper.write_text(replace(code, 'yield public, data / "control.db",', 'yield public, p.pid,'))
    from test_handoff import stock
    root = work/"timed"
    (root/"data").mkdir(parents=True)
    shutil.copyfile(snapshot, root/"data/control.db")
    print("same backup SHA256", sha256(snapshot.read_bytes()).hexdigest(), settings, flush=True)
    with stock(native, root) as (port, pid, _):
        yield [("stock", port, pid)]


def measure(ev, ports):
    children = {name: workers(pid) for name, _, pid in ports}
    assert len(children["restored"]) == 4 and not children.get("stock")

    def cpu(name, pid):
        return sum(time.clock_gettime_ns((~p << 3) | 2) for p in [pid, *children[name]])

    def sample(port, mode, wire):
        start = time.perf_counter_ns()
        with ev.request(port, "bulk", mode, ev.BLOCK) as sock, ev.response(sock) as r:
            assert r.chunked and r.getheader("Content-Encoding", "identity") == mode
            data = r.read()
            end = time.perf_counter_ns()
        assert data == wire
        assert (zlib.decompress(data, 31) if mode == "gzip" else data) == ev.BLOCK*8
        return (end-start)/1e6, end

    assert ev.BLOCK == profile_gzip.BLOCK
    for _, port, _ in ports:
        assert ev.read(port, "ok") == b"first-version"
    for clients in (1, 2):
        with ThreadPoolExecutor(clients) as pool:
            for mode, wire in (("identity", ev.BLOCK*8), ("gzip", profile_gzip.expected())):
                expected = {name: wire for name, _, _ in ports}
                if mode == "gzip" and "stock" in expected:
                    expected["stock"] = wire[:9]+b"\x03"+wire[10:]
                    assert sha256(expected["stock"]).hexdigest() == profile_gzip.STOCK
                costs = {name: [] for name in expected}
                elapsed = {name: [] for name in expected}
                batch_ns = {name: 0 for name in expected}
                for i in range(ROUNDS+2):
                    for name, port, pid in ports[::-1 if i % 2 else 1]:
                        begin = cpu(name, pid)
                        start = time.perf_counter_ns()
                        pending = [pool.submit(sample, port, mode, expected[name]) for _ in range(clients)]
                        times, ends = zip(*(future.result() for future in pending))
                        used = (cpu(name, pid)-begin)/clients/1e6
                        if i >= 2:
                            costs[name].append(used)
                            elapsed[name].extend(times)
                            batch_ns[name] += max(ends)-start
                for name, _, pid in ports:
                    assert workers(pid) == children[name]
                    durations = sorted(elapsed[name])
                    tail = durations[math.ceil(.95*len(durations))-1]
                    print(name, mode, clients, len(durations), "CPU median, wall median and p95 (ms)",
                          *(round(x, 3) for x in (median(costs[name]), median(durations), tail)),
                          "req/s", round(1e9*len(durations)/batch_ns[name], 1),
                          "wire", len(expected[name]), sha256(expected[name]).hexdigest(), flush=True)


def main(linux, sqlite, stock, native=None):
    if native is not None and sha256(native.read_bytes()).hexdigest() != NATIVE:
        raise SystemExit("unexpected B12 native stock DD digest")
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        ev, elf, _ = build_native(work, linux, instrument=lambda _: None, sqlite=sqlite, revision=LINUX, routed=True)
        snapshots(ev, work/"native/fixture/server", stock, work)
        path = work/"first-version"
        leaders = []
        count = (ROUNDS+2)*6 + 2
        with reference(work, native, path/"control.db") as other:
            with ev.server(elf, b"", count, DEADLINE, cwd=path, leaders=leaders) as (port, stats):
                measure(ev, [("restored",port,leaders[0]), *other])
                # Keep restored CPU clocks alive until all samples have finished.
                assert ev.read(port, "ok") == b"first-version"
            assert stats[0].parallel >= 2 and not stats[0].cancelled


if __name__ == "__main__":
    args = sys.argv[1:]
    if not __debug__ or not (len(args) == 3 or (len(args) == 5 and args[3] == "--native-stock")):
        raise SystemExit("REQUIRED usage: python3 integration/bench_gzip.py ../goose-linux ../goose-sqlite /path/to/stock/dd_server [--native-stock /path/to/native/dd_server]")
    main(*(Path(p).resolve() for p in args[:3]), native=Path(args[4]).resolve() if len(args) == 5 else None)
