"""C36. Match stock and staged DD under guest suspension, resets and slow readers."""
import argparse
import hashlib
import math
import os
from pathlib import Path
import statistics
import tempfile
import time

from bench_transport import reference, stock
from guest_stream import select_server
from test_native_stream import build_native
from test_guest_stream import ALL, cancel, decoded, headers, incremental, part
from test_transport import prerequisites


def run(ev, port, mode):
    with ev.request(port, "bulk", mode, ev.BLOCK, slow=True) as s, ev.response(s) as r:
        headers(r, mode)
        assert r.fp.peek(1)
        chunks = []
        # Leave even the first full chunk unread, including for very
        # compressible repeated data. A competing fetch must finish first.
        start = time.perf_counter()
        first, gap, _ = incremental(ev, port, mode)
        held = (time.perf_counter()-start)*1000
        while data := part(r):
            chunks.append(data)
            assert len(chunks) <= 9
        assert decoded(mode, chunks, True) == [ev.BLOCK]*8+[b""]*(len(chunks)-8)
    cancel(ev, port, mode)
    start = time.perf_counter()
    recovery, gap2, _ = incremental(ev, port, mode)
    return held, first, gap, (time.perf_counter()-start)*1000, recovery, gap2


def instrument(entry):
    from event_loop import replace
    call = "        let init = script_call(eng,"
    entry.write_text(replace(entry.read_text(), call, '        write_stderr("init\\n");\n'+call))


def compare(ev, elf, native, source, oracle):
    turns = 4
    print("CPUs", sorted(os.sched_getaffinity(0)), "guest", hashlib.sha256(source).hexdigest(),
          "body", hashlib.sha256(ev.BLOCK).hexdigest(), flush=True)
    assert hashlib.sha256(source).hexdigest() == "fcb77302a99ed82e933e2d2eed051d3b162d93a22e285537cead398727f6c21d"
    assert hashlib.sha256(ev.BLOCK).hexdigest() == "de7b17f84076644e094022d093cfa153f0e148d8587ee29b214d1dc2107ca091"
    count = 4*(1+turns*len(ALL))
    with tempfile.TemporaryFile() as ilog, tempfile.TemporaryFile() as nlog:
        with stock(oracle, source, scriptw=True) as ref, \
             ev.server(elf, source, count, stderr=ilog) as (target, istats), \
             ev.server(native, source, count, stderr=nlog) as (direct, nstats):
            servers = [("stock", ref), ("interpreted", target), ("native", direct)]
            values = {side: [] for side, port in servers}
            print("side mode held_ms first_ms gap_ms reset_ms reset_first_ms reset_gap_ms")
            for side, port in servers:
                cold = run(ev, port, "identity")
                print(side, "cold-identity", *(round(x, 2) for x in cold), flush=True)
            for i in range(turns):
                for j, mode in enumerate(ALL):
                    offset = (i*len(ALL)+j)%3
                    for side, port in servers[offset:] + servers[:offset]:
                        sample = run(ev, port, mode)
                        print(side, mode, *(round(x, 2) for x in sample), flush=True)
                        values[side].append(sample)
        for name, log in (("native", nlog), ("interpreted", ilog)):
            log.seek(0)
            lines = log.read().splitlines()
            assert lines.count(b"init") >= 2
            expected = 2 if name == "native" else 0
            assert lines.count(b"opened") == lines.count(b"closed") == expected, lines
            assert not set(lines) - {b"opened", b"closed", b"init"}, lines
            print(name, "dd_init calls", lines.count(b"init"), flush=True)
    for stats in (istats, nstats):
        result, = stats
        assert result.waits and result.cancelled == count//4 and result.parallel >= count//4
        assert result.peak <= 65536
    for side, samples in values.items():
        assert len(samples) == 20
        for name, column in zip(("held", "held_first", "held_gap", "reset", "reset_first", "reset_gap"),
                                zip(*samples), strict=True):
            p95 = sorted(column)[math.ceil(.95*len(column))-1]
            print("summary", side, name, "p50/p95/max ms",
                  *(round(x, 2) for x in (statistics.median(column), p95, max(column))),
                  "below_70_ms", sum(x < 70 for x in column) if name.endswith("gap") else "n/a")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("checkout")
    parser.add_argument("--oracle", type=Path, required=True)
    options = parser.parse_args()
    if not __debug__:
        raise SystemExit("Python assertions required")
    prerequisites(options.checkout)
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        oracle = reference(work, options.oracle)
        ev, native, source = build_native(work, options.checkout, instrument=instrument)
        control = work / "control"
        control.mkdir()
        src = ev.full_dd.sources(control)
        ev.dd.install_tcp(src)
        entry = select_server(ev, src)
        instrument(entry)
        assert ev.javascript(control) == source
        ev.audit(entry, lambda elf: compare(ev, elf, native, source, oracle), large_host=True)
