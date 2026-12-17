"""Interrupt saturated, fragmented DD streams and measure resident high-water."""
from pathlib import Path
import random
import re
import select
import subprocess
import sys

from test_owner import probe
from test_workers import stock, chunk



def highwater(pid):
    data = Path(f"/proc/{pid}/status").read_text()
    return int(re.search(r"^VmHWM:\s+(\d+) kB$",data,re.M)[1])


def verify(elf):
    import test_event as ev
    from worker_usage import usage
    raw = random.Random(322).randbytes(270123)
    marks = []
    with ev.adopt_orphans(), subprocess.Popen([elf], start_new_session=True, stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        try:
            proc.stdin.write(raw)
            proc.stdin.flush()
            for _ in range(3):
                if not select.select([proc.stdout], [], [], 30)[0]:
                    raise TimeoutError("missing owner memory sample")
                marker = proc.stdout.readline()
                if marker != b"sample\n":
                    raise AssertionError((marker,proc.communicate(timeout=5)))
                pid = proc.pid
                ids = [pid, *sorted(usage(pid))]
                assert len(ids) == 3
                marks.append({p:highwater(p) for p in ids})
                print("owner VmHWM KiB",marks[-1],flush=True)
                proc.stdin.write(b"next\n")
                proc.stdin.flush()
            wire, err = proc.communicate(timeout=30)
        finally:
            joined = ev.drain_group(proc)
    assert (joined,proc.returncode,err) == (0,0,b"")
    assert marks[0].keys() == marks[1].keys() == marks[2].keys()
    assert all(marks[2][p]-marks[0][p] <= 8192 for p in marks[0]), marks
    remaining = set(range(16))
    while wire:
        i = wire[0]
        remaining.remove(i)
        part, wire = chunk(wire[1:])
        assert stock("gzip",[part],complete=False) == [bytes([i])+raw]
    assert not remaining


if __name__ == "__main__":
    if len(sys.argv) != 2 or not __debug__:
        raise SystemExit("REQUIRED usage: python3 integration/test_churn.py ../goose-linux")
    probe(Path(sys.argv[1]).resolve(),"churn.goose",verify)
