"""C41. Negotiated stream ownership over live DD replacement and rollback."""
from pathlib import Path
import os
import sqlite3
import subprocess
import sys
import tempfile
import time

from test_guest_stream import ALL, decoded, headers, part
from test_native_stream import build_native
import reset_stream

LIVE = "b89d44f5115be9ab2d67db4a2fb56e06c7140583"
SQLITE = "2024-08-13 09:16:08 c9c2ab54ba1f5f46360f1b4f35d849cd3f080e6fc2b6c60e91b16c63f69aalt1"


def install(entry):
    import generation
    reset_stream.instrument(entry)
    generation.install(entry)


def prefix(response, mode, want):
    headers(response, mode)
    first = part(response)
    assert first and decoded(mode, [first], False) == [want]
    return first


def finish(response, mode, first, version):
    pieces = [first]
    while packet := part(response):
        pieces.append(packet)
        assert len(pieces) <= 3
    assert decoded(mode, pieces, True) == [version+b"-first", version+b"-last"]+[b""]*(len(pieces)-2)


def counters(pid):
    # An eventfd inode does not identify its counter. Linux fdinfo does.
    events = []
    for info in (Path("/proc")/str(pid)/"fdinfo").iterdir():
        try:
            fields = dict(line.split(":", 1) for line in info.read_text().splitlines())
        except FileNotFoundError:
            continue  # a short-lived request socket may already be closed
        if "eventfd-id" not in fields:
            continue
        assert int(fields["eventfd-semaphore"]) == 0
        required = os.O_NONBLOCK | os.O_CLOEXEC
        assert int(fields["flags"], 8) & required == required
        events.append(int(fields["eventfd-id"]))
    return events


def shared_counter(owner, workers_expected=4):
    from worker_usage import usage
    workers = usage(owner)
    assert len(workers) == workers_expected, workers
    event, = counters(owner)
    for pid in workers:
        assert counters(pid) == [event], (owner, pid, event)
    return event


def stream(port, mode, version=b"one"):
    import test_event as ev
    start = time.perf_counter_ns()
    with ev.request(port,"stream",mode) as client, ev.response(client) as response:
        first = prefix(response, mode, version+b"-first")
        elapsed = (time.perf_counter_ns()-start)/1e6
        finish(response, mode, first, version)
    return elapsed


def cross(host, old, new, pending, mode, *, workers=4):
    import live_dd
    import test_event as ev
    generations = set(live_dd.usage(host.proc.pid))
    previous, = generations - {pending}
    assert pending in generations and not counters(host.proc.pid)
    assert not counters(pending), "unarmed generation owns a completion fd"
    old_event = shared_counter(previous,workers)
    with ev.request(host.port,"hold",mode) as client, ev.response(client) as response:
        first = prefix(response, mode, old+b"-first")
        host.activate(pending)
        # Activation arms the new pool before draining the old one.
        assert shared_counter(pending,workers) != old_event
        stream(host.port, mode, new)
        finish(response, mode, first, old)
        print("crossed",mode,old,new,flush=True)


def verify(linux, elf, oracle):
    sys.path.insert(0, str(linux/"integration"))
    import live_dd
    with sqlite3.connect(":memory:") as db:
        assert db.execute("SELECT sqlite_source_id()").fetchone() == (SQLITE,)

    # Each mode sees both directions. The same lane numbers can be live
    # simultaneously in the old and new pools, with distinct encoder owners.
    modes = iter(ALL*2)
    def switch(host, old, new, pending):
        mode = next(modes)
        cross(host, old, new, pending, mode)

    live_dd.exercise(elf,oracle,transition=switch,workers=4,rounds=2*len(ALL))
    for mode in ALL:
        live_dd.cancel(elf,oracle,mode=mode,first=prefix,marker=b"in-loop")
    live_dd.compare(elf,oracle,measure=stream,modes=ALL)


def main(checkout, sqlite, oracle):
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        ev, elf, _ = build_native(work,checkout,sqlite=sqlite,instrument=install,revision=LIVE)
        subprocess.run(["bash","-ec",'source scripts/reference.sh && "$@"',"gate",
                        sys.executable,"-B","-u",Path(__file__).resolve(),"--oracle",
                        ev.dd.ROOT,elf,oracle],cwd=work/"native/fixture/server",timeout=300,check=True)


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("assertions required")
    if len(sys.argv) == 5 and sys.argv[1] == "--oracle":
        verify(*map(Path,sys.argv[2:]))
    elif len(sys.argv) == 4:
        main(*[Path(p).resolve() for p in sys.argv[1:]])
    else:
        raise SystemExit("REQUIRED usage: python3 integration/test_live_generation.py ../goose-linux ../goose-sqlite /path/to/stock/dd_server")
