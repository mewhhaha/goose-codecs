"""C44/C47/C52. Matched B12 public traffic on restored and native stock DD."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager, ExitStack
from hashlib import sha256
import math
import os
import random
from pathlib import Path
import shutil
from statistics import median
import subprocess
import sys
import tempfile
import time
import zlib

from test_owner import LINUX
from test_native_stream import build_native
from test_restored import snapshots

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/"tests"))
import profile_gzip
import cpu_split
import queue_profile

C68 = "30e0d32152cc54f164e141736191dd3e9f578312"
C59 = "d411cd43dd67203d1082506ceb5a2e69d4bbfaf6"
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


def measure(ev, ports, cohorts, rounds, splits, single, payload):
    children = {name: workers(pid) for name, _, pid in ports}
    assert all(len(pids) == (0 if name == "stock" else 3 if single and name == "restored" else 4) for name,pids in children.items())

    def cpu(name, pid):
        return {p: time.clock_gettime_ns((~p << 3) | 2) for p in [pid, *children[name]]}

    def sample(port, mode, wire):
        start = time.perf_counter_ns()
        with ev.request(port, "bulk", mode, payload) as sock, ev.response(sock) as r:
            assert r.chunked and r.getheader("Content-Encoding", "identity") == mode
            data = r.read()
            end = time.perf_counter_ns()
        assert data == wire
        assert (zlib.decompress(data, 31) if mode == "gzip" else data) == payload*8
        return (end-start)/1e6, end

    z = zlib.compressobj(2,zlib.DEFLATED,31)
    oracle = b"".join(z.compress(payload)+z.flush(zlib.Z_SYNC_FLUSH) for _ in range(8))+z.flush()
    wire_gzip = oracle[:9]+b"\xff"+oracle[10:]
    if payload == profile_gzip.BLOCK:
        assert wire_gzip==profile_gzip.expected() and sha256(oracle).hexdigest()==profile_gzip.STOCK
    for _, port, _ in ports:
        assert ev.read(port, "ok") == b"first-version"
    samples = {}
    for cohort in range(cohorts):
        for clients in (1, 2):
            with ThreadPoolExecutor(clients) as pool:
                for mode, wire in (("identity", payload*8), ("gzip", wire_gzip)):
                    expected = {name: wire for name, _, _ in ports}
                    if mode == "gzip" and "stock" in expected:
                        expected["stock"] = oracle
                    costs = {name: [] for name in expected}
                    elapsed = {name: [] for name in expected}
                    cpu_ns = {name: 0 for name in expected}
                    batch_ns = {name: 0 for name in expected}
                    for i in range(rounds+2):
                        # Balance position across all servers, including the middle.
                        offset = (i + cohort) % len(ports)
                        for name, port, pid in ports[offset:] + ports[:offset]:
                            trace = splits.get(name)
                            queued = isinstance(trace,queue_profile.Queue)
                            if queued:
                                before = queue_profile.sample([pid,*children[name]])
                            begin = cpu(name, pid)
                            start = time.perf_counter_ns()
                            pending = [pool.submit(sample, port, mode, expected[name]) for _ in range(clients)]
                            times, ends = zip(*(future.result() for future in pending))
                            delta = {p: ns-begin[p] for p,ns in cpu(name,pid).items()}
                            used = sum(delta.values())/clients/1e6
                            if queued:
                                after = queue_profile.sample([pid,*children[name]])
                                changes = [x-y for x,y in zip(after,before,strict=True)]
                                trace.record(mode,clients,i>=2,changes)
                            elif trace:
                                trace.record(mode,clients,pid,delta,i>=2)
                            if i >= 2:
                                cpu_ns[name] += sum(delta.values())
                                costs[name].append(used)
                                elapsed[name].extend(times)
                                batch_ns[name] += max(ends)-start
                    for name, _, pid in ports:
                        assert workers(pid) == children[name]
                        pids = [pid, *children[name]]
                        peak = sum(int(line.split()[1]) for p in pids for line in
                                   Path(f"/proc/{p}/status").read_text().splitlines() if line.startswith("VmHWM:"))
                        assert peak > 0
                        print("resources", cohort+1, name, mode, clients, cpu_ns[name], peak,
                              Path(f"/proc/{pid}/exe").stat().st_size)
                        durations = sorted(elapsed[name])
                        tail = durations[math.ceil(.95*len(durations))-1]
                        samples.setdefault((name,mode,clients), []).append(
                            (median(costs[name]), durations, batch_ns[name]))
                        print("cohort", cohort+1, name, mode, clients, len(durations), "CPU median, wall median and p95 (ms)",
                              *(round(x, 3) for x in (median(costs[name]), median(durations), tail)),
                              "req/s", round(1e9*len(durations)/batch_ns[name], 1),
                              "wire", len(expected[name]), sha256(expected[name]).hexdigest(), flush=True)

    if cohorts == 1:
        return
    for (name, mode, clients), batches in samples.items():
        assert len(batches) == cohorts
        cpu_ms, times, ns = zip(*batches)
        wall = sorted(x for group in times for x in group)
        assert len(wall) == rounds*clients*cohorts
        print("series", name, mode, clients, "CPU min/median/max, pooled wall p50/p95 (ms), req/s",
              *(round(x, 3) for x in (min(cpu_ms), median(cpu_ms), max(cpu_ms), median(wall),
                                       wall[math.ceil(.95*len(wall))-1], len(wall)*1e9/sum(ns))))
        if name == "restored":
            baseline = samples['dual' if single else profile_gzip.BASE[:7],mode,clients]
            ratios = [x/y[0] for x,y in zip(cpu_ms,baseline)]
            print("paired", mode, clients, "CPU current/prior", *(round(x,4) for x in ratios))


def build_prior(work, sqlite, instrument, single):
    # Preserve the C59 adapter as well as its codec implementation.
    # Older comparisons vary the codec only, as in their original series.
    from guest_stream import select_server
    import native_audit
    previous = None if single else profile_gzip.baseline(work)
    provider = None
    if previous is not None:
        # Use the immutable, pinned pre-change adapter so the previous
        # library needs no support for the new owned output interface.
        import importlib.util
        selector = work/"integration"
        selector.mkdir()
        for path in ("dd_owner.py","dd_owner.goose"):
            (selector/path).write_bytes(subprocess.check_output(
                ["git","show",(profile_gzip.BASE if profile_gzip.BASE in (profile_gzip.C60, C68) else C59)+":integration/"+path],cwd=profile_gzip.ROOT))
        (work/"src").mkdir()
        (work/"src/codecs").symlink_to(previous)
        spec = importlib.util.spec_from_file_location("prior_owner",selector/"dd_owner.py")
        old = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(old)
        provider = old.install
    def select(ev, src):
        entry = select_server(ev, src, native=True, sqlite=sqlite, routed=True,provider=provider)
        link = src/"codecs"
        assert link.is_symlink() and link.resolve() == (previous or profile_gzip.ROOT/"src/codecs")
        instrument(entry)
        return entry
    build = work/"prior"
    build.mkdir()
    return native_audit.compile_and_audit(build, event=True, event_stage=select)


def main(linux, sqlite, stock, native=None, *, compare=False, series=False, split=False, queue=False, single=False, resources=False):
    if native is not None and sha256(native.read_bytes()).hexdigest() != NATIVE:
        raise SystemExit("unexpected B12 native stock DD digest")
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        instrument = queue_profile.instrument if queue else cpu_split.instrument if split else lambda _: None
        def first(entry):
            if single:
                import pool_trial
                pool_trial.single(entry)
            if split:
                cpu_split.stage(work/"linux")
            instrument(entry)
        ev, elf, _ = build_native(work, linux, instrument=first, sqlite=sqlite, revision=LINUX, routed=True)
        binaries = {"restored": elf}
        if compare:
            binaries["dual" if single else profile_gzip.BASE[:7]] = build_prior(work, sqlite, instrument, single)
        else:
            print("::notice::Prior DD revision NOT RUN. Use --compare with git history.")
        snapshots(ev, work/"native/fixture/server", stock, work)
        path = work/"first-version"
        # One sentinel per trial, one at the end and two warmups per group.
        # Each series cohort measures eight full rotations of three servers.
        cohorts, rounds = (5,24) if series else (1,ROUNDS)
        assert ev.BLOCK==profile_gzip.BLOCK
        cases = [("A",ev.BLOCK)]
        if resources:
            cases.extend([("B",ev.BLOCK),("C",ev.BLOCK),("short",random.Random(43).randbytes(32767)),
                          ("other",random.Random(44).randbytes(32768))])
        count = (cohorts*(rounds+2)*6 + 1)*len(cases) + 1
        results = []
        with reference(work, native, path/"control.db") as other, ExitStack() as stack:
            ports = []
            splits = {}
            for name, binary in binaries.items():
                directory = work/("run-"+name)
                shutil.copytree(path, directory)
                leaders = []
                stderr = None
                if split or queue:
                    stderr = stack.enter_context(tempfile.TemporaryFile())
                    splits[name] = queue_profile.Queue(stderr) if queue else cpu_split.Split(stderr)
                port, stats = stack.enter_context(ev.server(
                    binary, b"", count, DEADLINE, cwd=directory, leaders=leaders, stderr=stderr))
                ports.append((name, port, leaders[0]))
                results.append(stats)
            for case,payload in cases:
                print("trial",case,len(payload),sha256(payload).hexdigest(),flush=True)
                measure(ev, ports + other, cohorts, rounds, splits, single, payload)
            for name, split_run in splits.items():
                split_run.report(name)
            # Keep every worker alive through its last CPU sample.
            for _, port, _ in ports:
                assert ev.read(port, "ok") == b"first-version"
        for stats in results:
            record, = stats
            assert record.parallel >= 2 and not record.cancelled
            assert record.served == count and record.started == count-len(cases)-1
            assert record.emitted == 8*record.started


if __name__ == "__main__":
    args = sys.argv[1:]
    resources = "--resources" in args
    if resources:
        args.remove("--resources")
        if ("--series" not in args or not set(args)&{"--c60","--c68"}) or set(args)&{"--split","--queue"}:
            raise SystemExit("--resources requires --series with --c60 or --c68 without profiling")
    if "--c68" in args:
        if set(args) & {"--compare","--before-filter","--before-slide","--single","--c59","--c60"}:
            raise SystemExit("choose one baseline")
        args.remove("--c68")
        profile_gzip.BASE = C68
        args.append("--compare")
    if "--c60" in args:
        if set(args) & {"--compare", "--before-filter", "--before-slide", "--single", "--c59"}:
            raise SystemExit("choose one baseline")
        args.remove("--c60")
        profile_gzip.BASE = profile_gzip.C60
        args.append("--compare")
    if "--c59" in args:
        if set(args) & {"--compare", "--before-filter", "--before-slide", "--single"}:
            raise SystemExit("choose one baseline")
        args.remove("--c59")
        profile_gzip.BASE = C59
        args.append("--compare")
    if "--before-filter" in args:
        if set(args) & {"--compare", "--before-slide", "--single"}:
            raise SystemExit("choose one baseline")
        args.remove("--before-filter")
        profile_gzip.BASE = profile_gzip.BEFORE_FILTER
        args.append("--compare")
    single = "--single" in args
    if single:
        args.remove("--single")
        if "--series" not in args or "--compare" in args or "--before-slide" in args or "--split" in args or len(os.sched_getaffinity(0)) != 2:
            raise SystemExit("--single requires a two-CPU --series with the same codec and a separate run from --split")
        args.append("--compare")
    split = "--split" in args
    if split:
        args.remove("--split")
    queue = "--queue" in args
    if queue:
        args.remove("--queue")
        if split or len(os.sched_getaffinity(0)) != 2:
            raise SystemExit("--queue requires exactly two CPUs and a separate run from --split")
    if "--before-slide" in args:
        args.remove("--before-slide")
        profile_gzip.BASE = profile_gzip.BEFORE_SLIDE
        args.append("--compare")
    compare = "--compare" in args
    if compare:
        args.remove("--compare")
    series = "--series" in args
    if series:
        args.remove("--series")
        if not compare or len(args) != 5:
            raise SystemExit("--series requires --compare and --native-stock")
    if not __debug__ or not (len(args) == 3 or (len(args) == 5 and args[3] == "--native-stock")):
        raise SystemExit("REQUIRED usage: python3 integration/bench_gzip.py ../goose-linux ../goose-sqlite /path/to/stock/dd_server [--native-stock /path/to/native/dd_server] [--compare|--before-slide|--before-filter|--c59|--c60|--c68|--single] [--series] [--resources] [--split|--queue]")
    main(*(Path(p).resolve() for p in args[:3]), native=Path(args[4]).resolve() if len(args) == 5 else None,
         compare=compare, series=series, split=split, queue=queue, single=single, resources=resources)
