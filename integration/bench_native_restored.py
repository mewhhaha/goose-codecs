"""Compare fresh DD restarts on byte-identical stock backups and live HTTP."""
from pathlib import Path
import shutil
import statistics
import sys
import tempfile
import time

from test_guest_stream import ALL, incremental
from test_native_stream import build_native
from test_restored import snapshots


def timed(entry):
    from event_loop import replace
    text = entry.read_text()
    for name, start, end in [
        ("restore", "    if !load_routes()", "    wake = linux::wakeup();"),
        ("open", "        let key = task.key;", "            // Retire periodically"),
        ("prepare", "    let module, e = wrt::engine_compile_module(eng,bytes);", "    script_cache.modules.push(ScriptModule"),
        ("init", "        let init = script_call(eng,", "        if init.kind != wrt::OutcomeKind.Returned"),
    ]:
        text = replace(text, start, f"        let {name}_t = clock_ns();\n"+start)
        text = replace(text, end, f'        measured("{name}",{name}_t);\n'+end)
    entry.write_text(text+'''
fn measured(name: const u8[:], t: i64) {
    var line: u8[>..] = [];
    format(line,name," ",clock_ns()-t,"\\n");
    write_stderr(line);
}
''')


def compare(ev, elf, work, oracle):
    from test_handoff import stock
    cwd = work/"first-version"
    data = work/"data"
    data.mkdir()
    target = data/"control.db"
    samples = {}
    for turn in range(3):
        for side in (("stock", "native") if turn%2 == 0 else ("native", "stock")):
            with tempfile.TemporaryFile() as log:
                if side == "stock":
                    shutil.copyfile(cwd/"control.db", target)
                    for suffix in ("-wal", "-shm", "-journal"):
                        Path(str(target)+suffix).unlink(missing_ok=True)
                    run = stock(oracle,work)
                else:
                    run = ev.server(elf,b"",2+len(ALL),cwd=cwd,stderr=log)
                start = time.perf_counter()
                with run as (port, *_):
                    ready = time.perf_counter()
                    first, gap, size = incremental(ev,port,"identity")
                    assert ev.read(port,"ok") == b"first-version"
                    results = {mode: incremental(ev,port,mode) for mode in ALL}
                ms = (ready-start)*1000
                values = [ms, first, ms+first, gap, *[results[k][0] for k in ALL]]
                samples.setdefault(side,[]).append(values)
                print(side, turn, *(round(n,2) for n in values),flush=True)
                if side == "native":
                    log.seek(0)
                    lines = log.read().splitlines()
                    assert lines.count(b"opened") == lines.count(b"closed") == 3, lines
                    for phase, count in [(b"prepare", 2), (b"restore", 1), (b"init", 3), (b"open", 3)]:
                        values_ns = [int(row.split()[1]) for row in lines if row.startswith(phase+b" ")]
                        assert len(values_ns) == count and min(values_ns) > 0, lines
                    print("phases ns",lines,flush=True)
    print("ms: ready, cold first, launch to first, cold gap, warm first",*ALL)
    for side, values in samples.items():
        print(side, "median", *(round(statistics.median(col),2) for col in zip(*values,strict=True)))


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 4:
        raise SystemExit("REQUIRED usage: python3 integration/bench_native_restored.py ../goose-linux ../goose-sqlite /path/to/stock/dd_server")
    linux, sqlite, oracle = (Path(p).resolve() for p in sys.argv[1:])
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        ev, elf, _ = build_native(work, linux, sqlite=sqlite, instrument=timed)
        snapshots(ev, work/"native/fixture/server", oracle, work)
        compare(ev,elf,work,oracle)
