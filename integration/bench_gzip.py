"""C44/C47. Matched B12 public traffic on restored and native stock DD."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager, ExitStack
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
    assert all(len(pids) == (0 if name == "stock" else 4) for name,pids in children.items())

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
                    # Balance position across all servers, including the middle.
                    offset = i % len(ports)
                    for name, port, pid in ports[offset:] + ports[:offset]:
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


def build_prior(work, sqlite):
    # Use the same staged Linux revision and DD queue adapter. Switch only
    # the codec source link in the disposable tree, before the traced build.
    from guest_stream import select_server
    import native_audit
    previous = profile_gzip.baseline(work)
    def select(ev, src):
        entry = select_server(ev, src, native=True, sqlite=sqlite, routed=True)
        link = src/"codecs"
        assert link.is_symlink() and link.resolve() == profile_gzip.ROOT/"src/codecs"
        link.unlink()
        link.symlink_to(previous)
        return entry
    build = work/"prior"
    build.mkdir()
    return native_audit.compile_and_audit(build, event=True, event_stage=select)


def main(linux, sqlite, stock, native=None, *, compare=False):
    if native is not None and sha256(native.read_bytes()).hexdigest() != NATIVE:
        raise SystemExit("unexpected B12 native stock DD digest")
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        ev, elf, _ = build_native(work, linux, instrument=lambda _: None, sqlite=sqlite, revision=LINUX, routed=True)
        binaries = {"restored": elf}
        if compare:
            binaries[profile_gzip.BASE[:7]] = build_prior(work, sqlite)
        else:
            print("::notice::Prior DD revision NOT RUN. Use --compare with git history.")
        snapshots(ev, work/"native/fixture/server", stock, work)
        path = work/"first-version"
        count = (ROUNDS+2)*6 + 2
        results = []
        with reference(work, native, path/"control.db") as other, ExitStack() as stack:
            ports = []
            for name, binary in binaries.items():
                directory = work/("run-"+name)
                shutil.copytree(path, directory)
                leaders = []
                port, stats = stack.enter_context(ev.server(
                    binary, b"", count, DEADLINE, cwd=directory, leaders=leaders))
                ports.append((name, port, leaders[0]))
                results.append(stats)
            measure(ev, ports + other)
            # Keep every worker alive through its last CPU sample.
            for _, port, _ in ports:
                assert ev.read(port, "ok") == b"first-version"
        for stats in results:
            assert stats[0].parallel >= 2 and not stats[0].cancelled


if __name__ == "__main__":
    args = sys.argv[1:]
    compare = "--compare" in args
    if compare:
        args.remove("--compare")
    if not __debug__ or not (len(args) == 3 or (len(args) == 5 and args[3] == "--native-stock")):
        raise SystemExit("REQUIRED usage: python3 integration/bench_gzip.py ../goose-linux ../goose-sqlite /path/to/stock/dd_server [--native-stock /path/to/native/dd_server] [--compare]")
    main(*(Path(p).resolve() for p in args[:3]), native=Path(args[4]).resolve() if len(args) == 5 else None,
         compare=compare)
