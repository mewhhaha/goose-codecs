"""Instrument the C32 host. Monotonic timestamps cross fork boundaries."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import os
from pathlib import Path
import statistics
import sys
import tempfile
import time

from bench_guest_stream import exchange, validate
from guest_stream import stage
from test_guest_stream import ALL
from test_transport import prerequisites
from test_restored import snapshots
from worker_host import LINUX

BASELINE = '3d2a742e0afb2fb75d0a230410420bb6f2d08376'


def instrument(entry):
    from event_loop import replace
    s = entry.read_text()
    # Guest invocations include interpreter host callbacks. Suspension is
    # outside these intervals. The monotonic clock is common to all lanes.
    s += '''
fn trace(label: const u8[:], lane: i64) {
    let tick = clock_ns();
    var buf: u8[>..] = [];
    format(buf,tick," ",lane," ",label,"\\n");
    write_stderr(buf);
}
var profiling_lane: i64 = -1;
'''
    def mark(marker, label, lane="lane", after=False):
        nonlocal s
        op = f'trace("{label}",{lane});'
        s = replace(s, marker, marker+' '+op if after else op+' '+marker)

    s = replace(s, "    var rc = dd_scriptw_submit(slot,",
                '    if module_key > 0 { trace("fetch",slot); } var rc = dd_scriptw_submit(slot,')
    mark("var rc = dd_scriptw_submit(slot,", "send", "slot")
    mark("        let init = script_call(eng,", "building")
    mark("        if init.kind !=", "built")
    mark('    let mode = "0";', "spawn")
    s = replace(s, '    let mode = "0";', '    profiling_lane = lane; let mode = "0";')
    assert s.count("if lane != SYNC_LANE { executor::acquire(); }") == 3
    s = s.replace("if lane != SYNC_LANE { executor::acquire(); }",
                  'trace("received",lane); if lane != SYNC_LANE { executor::acquire(); } trace("permit",lane);')
    mark("    var msg = ScriptResult {", "publish")
    mark("            g_fetch.local_reads += reply.local_reads;", "result", "reply.lane")
    # Correlate by operation, including trailer work after a lane has
    # been reused. Reserve trace IDs 0..8 for guest and startup lanes.
    mark("        work.sid = encode_serial;", "encode_send", "work.sid+16", after=True)
    mark("        encode_work(job, done, state, false);", "encode_begin", "job.sid+16")
    mark("        assert(done.wire.len < 64000);", "encode_end", "job.sid+16")
    mark("        g_encoding.pending -= 1;", "encoded", "done.sid+16")
    mark("        let n = tcp::wait(poll, wait_ms);", "wait", "-1")
    mark("        let n = tcp::wait(poll, wait_ms);", "ready", "-1", True)
    for fn in ["invoke_func_with_host", "run_active_frames"]:
        call = next(line.strip() for line in s.splitlines() if line.strip().startswith("return wrt::"+fn+"("))
        s = replace(s, call, 'trace("step",profiling_lane); let outcome = '+call[7:]+
                    ' trace("stepped",profiling_lane); return outcome;')
    mark("    let e = wrt::install_segment(", "install")
    mark("    if !wtype::err_is_ok(e) { return wrt::stack_result(e); }\n    trace(\"step\"", "installed")
    entry.write_text(s)


def sample(ev, elf, db, body, mode, log):
    # Start a fresh host with stderr redirected only while spawning.
    with ExitStack() as stack:
        stream = stack.enter_context(log.open("wb"))
        old = os.dup(2)
        try:
            os.dup2(stream.fileno(), 2)
            port, stats = stack.enter_context(ev.server(elf, b"", 8, cwd=db))
        finally:
            os.dup2(old, 2)
            os.close(old)
        def run():
            start = time.monotonic_ns()
            value = exchange(ev, port, mode, body)
            return start, time.monotonic_ns(), value
        samples = [run() for _ in range(4)]
        with ThreadPoolExecutor(2) as pool:
            for _ in range(2):
                jobs = [pool.submit(run) for _ in range(2)]
                samples.extend(job.result() for job in jobs)
    assert stats[0].parallel and not stats[0].cancelled
    size = validate(mode, body, [v for _, _, v in samples])
    return samples, size


def profile(ev, elf, src, stock, work, *, baseline):
    snapshots(ev, src, stock, work)
    body = (src / "dd_web_runtime.js").read_bytes()[:32768]
    for mode in ALL:
        log = work / (mode+".trace")
        samples, size = sample(ev, elf, work/"first-version", body, mode, log)
        print(mode, size, [round(v[2][1]*1000,2) for v in samples], flush=True)
        summarize(log, samples, mode, baseline=baseline)


def summarize(log, samples, mode, *, baseline):
    # Timestamps share the host clock across fork. Elapsed time on
    # distinct lanes and the event loop can overlap. Never sum that wait
    # into guest latency. A new request starts after ten Scriptw round trips.
    events = []
    for line in log.read_text().splitlines():
        stamp, lane, label = line.split()
        if lane != "8":  # synchronous startup validation
            events.append((int(stamp), int(lane), label))
    events.sort()
    bounds = [t for t, _, name in events if name == "fetch"]
    assert len(bounds) == len(samples) == 8
    for first, end, case in [(0, 1, "cold"), (1, 4, "serial"), (4, 8, "paired")]:
        lo = bounds[first]
        hi = bounds[end] if end < len(bounds) else events[-1][0]+1
        batch = [(t, lane, name) for t, lane, name in events if lo <= t < hi]
        count = end-first
        def duration(begin, finish, *, expected=None):
            pending = {}
            total = 0
            pairs = 0
            for t, lane, name in batch:
                if name == begin:
                    assert lane not in pending, (case, name, lane)
                    pending[lane] = t
                if name == finish:
                    total += t-pending.pop(lane)
                    pairs += 1
            assert not pending and (expected is None or pairs == expected*count), (case, begin, pairs)
            return total/1e6/count

        encode = 0 if mode == "identity" else 9
        codec = duration("encode_begin", "encode_end", expected=encode)
        xfer = (duration("send","received",expected=10)+duration("publish","result",expected=10)
                + duration("encode_send","encode_begin",expected=encode)
                + duration("encode_end","encoded",expected=encode))
        steps = duration("step", "stepped")
        permit = duration("received","permit",expected=10)
        resume = duration("install","installed",expected=9)
        setup = duration("building","built")
        calls = [v[1]*1000 for _, _, v in samples[first:end]]
        poll = [(t,name) for t, lane, name in events if lane == -1]
        assert [name for _,name in poll] == ["wait","ready"]*(len(poll)//2)
        # Clip wait spans at the first and last activity of the batch.
        last = max(t for t,lane,_ in batch if lane >= 0)
        wait = sum(max(0, min(last,b)-max(lo,a)) for (a,_),(b,_) in
                   zip(poll[::2], poll[1::2]))/1e6
        inits = sum(n == "building" for _, _, n in batch)
        if case == "serial":
            assert inits == (3 if baseline else 0), ("initialization regression", inits)
        print(case, mode, "ms/req mean", round(statistics.mean(calls),2),
              "init_count", inits,
              "init_incl", round(setup,2), "step", round(steps,2),
              "permit",round(permit,2), "transfer", round(xfer,2),
              "resume",round(resume,3), "codec", round(codec,2),
              "poll_ms/batch", round(wait,2), flush=True)


if __name__ == "__main__":
    baseline = sys.argv[1:2] == ["--baseline"]
    args = sys.argv[2:] if baseline else sys.argv[1:]
    if len(args) != 3 or not __debug__:
        raise SystemExit("REQUIRED usage: python3 integration/profile_restored.py [--baseline] ../goose-linux ../goose-sqlite /path/to/stock/dd_server")
    linux, sqlite, stock = (Path(p).resolve() for p in args)
    prerequisites(linux)
    revision = BASELINE if baseline else LINUX
    print("Linux revision", revision, "affinity",sorted(os.sched_getaffinity(0)), flush=True)
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        ev, entry, _ = stage(work, linux, sqlite=sqlite, revision=revision)
        instrument(entry)
        ev.audit(entry, lambda elf: profile(ev, elf, entry.parent, stock, work, baseline=baseline), large_host=True)
