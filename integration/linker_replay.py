"""C67. One C65 module linked by two trusted drivers, measured beside stock DD."""
from contextlib import ExitStack
from hashlib import sha256
import os
from pathlib import Path
import shutil
import sys
import tempfile

import bench_gzip as bench
import bench_memory
import profile_gzip

COHORTS, ROUNDS, TRIALS = 5, 24, "ABC"


def digest(path):
    return sha256(path.read_bytes()).hexdigest()


def capture(stage, control, image):
    # The control server only creates the backup. Print its digest instead
    # of requiring the Debian build, so record it with any results.
    import test_handoff
    test_handoff.STOCK = digest(control)
    for backup, expected in test_handoff.snapshots(stage, control):
        if expected == b"first-version":
            shutil.copyfile(backup, image)
    # reference() edits a private copy of this module before importing it.
    del sys.modules["test_handoff"]


def launch(ev, stack, work, image, name, elf, count):
    directory = work/("run-"+name)
    directory.mkdir()
    shutil.copyfile(image, directory/"control.db")
    leaders = []
    port, stats = stack.enter_context(ev.server(elf, b"", count, bench.DEADLINE, cwd=directory, leaders=leaders))
    return (name, port, leaders[0]), stats


def check(stats, count):
    record, = stats
    assert record.parallel >= 2 and not record.cancelled and record.served == count
    assert record.emitted == 8*record.started


def traffic(ev, work, image, native, elfs):
    # measure() compares "restored" with the arm named by this baseline.
    profile_gzip.BASE = "c65link"
    count = (COHORTS*(ROUNDS+2)*6+1)*len(TRIALS)+1
    with bench.reference(work, native, image) as other, ExitStack() as stack:
        started = [launch(ev, stack, work, image, name, elf, count) for name, elf in elfs.items()]
        ports = [port for port, _ in started]
        for trial in TRIALS:
            print("trial", trial, flush=True)
            bench.measure(ev, ports+other, COHORTS, ROUNDS, {}, False, ev.BLOCK)
        for _, port, _ in ports:
            assert ev.read(port, "ok") == b"first-version"
    for _, stats in started:
        check(stats, count)


def memory(ev, work, image, native, elf):
    # memory_table.py reads the candidate under its original C64 label.
    print("C64", os.environ["GOOSE_OPT"], digest(elf), elf.stat().st_size)
    count = 2+4*bench_memory.ROUNDS*bench_memory.BATCHES
    with bench.reference(work, native, image) as other, ExitStack() as stack:
        port, stats = launch(ev, stack, work, image, "C64", elf, count)
        bench_memory.exercise(ev, [port, *other])
    check(stats, count)
    print("PASS", count)


def main(mode, build, cross, control, native):
    sys.path.insert(0, str(build/"linux/integration"))
    import test_event as ev
    ev.javascript(build/"native")
    elfs = {"restored": cross, "c65link": build/"native/native.elf"}
    bench.NATIVE = digest(native)
    print("inputs", {k: digest(v) for k, v in elfs.items()}, "control", digest(control), "stock", bench.NATIVE)
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        image = work/"control.db"
        capture(build/"native/fixture/server", control, image)
        shutil.copytree(build/"linux", work/"linux", symlinks=True)
        sys.path.insert(0, str(work/"linux/integration"))
        if mode == "traffic":
            traffic(ev, work, image, native, elfs)
        else:
            memory(ev, work, image, native, elfs[mode])


if __name__ == "__main__":
    if (not __debug__ or len(sys.argv) != 6 or sys.argv[1] not in ("traffic", "restored", "c65link") or
            len(os.sched_getaffinity(0)) != 2 or os.environ.get("GOOSE_OPT") not in ("-O0", "-O2")):
        raise SystemExit("REQUIRED usage: two CPUs, GOOSE_OPT, linker_replay.py traffic|restored|c65link "
                         "C65_BUILD CROSS_ELF CONTROL_STOCK NATIVE_STOCK")
    main(sys.argv[1], *(Path(p).resolve() for p in sys.argv[2:]))
