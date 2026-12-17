"""Interrupt native guest CPU work after the first negotiated chunk."""
from contextlib import closing
import os
from pathlib import Path
import socket
import sqlite3
import struct
import subprocess
import sys
import tempfile
import time


def instrument(entry):
    # A console.log may issue more than one fd_write. Acknowledge only the
    # complete message in DD's own bounded log after processing the import.
    from event_loop import replace
    marker = "        let e = script_host(s,io,wrt::HOST_GOOSE,event as u32);"
    text = replace(entry.read_text(), "        assert(qput(done));", """
        if probing {
            var stale = copy(done);
            stale.sid -= 1;
            assert(qput(stale));
            stale.sid = done.sid;
            stale.handle = done.handle ^ (1 << 32);
            assert(qput(stale));
            stale.handle = done.handle;
            stale.slot = if done.slot == 0 { 1 } else { 0 };
            assert(qput(stale));
        }
        assert(qput(done));""")
    text = replace(text, "        if !accept_encoded(done) { continue; }", """
        if !accept_encoded(done) {
            if probing { write_stderr("discard-encoded\\n"); }
            continue;
        }
        if probing { write_stderr("accept-encoded\\n"); }""")
    entry.write_text(replace(text, marker, marker + """
        if probing && event == 1 && io.logs[..] == "spin\\n" { write_stderr("in-loop\\n"); }"""))


def capture(lib, src, stock, path):
    sys.path.insert(0, str(lib))
    from test_handoff import javascript, read, stock as server
    from event_loop import replace
    source = javascript(src.parent).decode()
    handler = '    if (req.url.endsWith("/stream")) {'
    source = replace(source, handler, '''
    if (req.url.endsWith("/spin-stream")) {
      return new Response(new ReadableStream({
        start(controller) {
          controller.enqueue(new TextEncoder().encode("initial"));
          setTimeout(() => {
            console.log("spin");
            while (true) {}
          }, 50);
        }
      }), {headers: {"Content-Type":"text/plain"}});
    }
'''+handler)
    with tempfile.TemporaryDirectory() as root, server(stock, Path(root)) as (port, db, post):
        post("/v1/deploy", dict(name="fixture", source=source, assets=[], server_modules=[],
                                config=dict(runtime="scriptw", public=True, bindings=[]), temporary=False))
        assert read(port, "ok") == b"fallback"
        with closing(sqlite3.connect(db.as_uri()+"?mode=ro", uri=True)) as live, \
             closing(sqlite3.connect(path/"control.db")) as backup:
            live.backup(backup)
            assert backup.execute("PRAGMA journal_mode=DELETE").fetchone() == ("delete",)


def verify(ev, elf, src, stock, work):
    from test_guest_stream import ALL, decoded, headers, incremental, part
    from worker_usage import usage
    path = work/"spin"
    path.mkdir()
    subprocess.run(["bash", "-ec", 'source scripts/reference.sh && /usr/bin/python3 -B "$@"',
                    "capture", Path(__file__).resolve(), ev.dd.ROOT/"integration", src, stock, path],
                   cwd=src, check=True, timeout=90)
    image = path/"control.db"
    before = image.read_bytes()

    def observed(token, count):
        limit = time.monotonic()+5
        while time.monotonic() < limit:
            marks = os.pread(log.fileno(), 1 << 20, 0).splitlines()
            if marks.count(token) == count:
                return
            time.sleep(.005)
        raise AssertionError((token, count, marks[-12:]))

    leaders, samples = [], []
    cycles = 4
    total = cycles*len(ALL)
    with tempfile.TemporaryFile() as log:
        with ev.server(elf, b"", total*3+1, cwd=path, deadline=20000, stderr=log,
                       extra=("probe",), leaders=leaders) as (port, stats):
            for turn, mode in enumerate(ALL*cycles, 1):
                with ev.request(port, "spin-stream", mode) as s, ev.response(s) as r:
                    headers(r, mode)
                    assert decoded(mode, [part(r)], False) == [b"initial"]
                    observed(b"in-loop", turn)
                    assert ev.read(port, "healthz") == b'{"ok":true}'
                    s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                observed(b"reset-reaped", turn)
                incremental(ev, port, mode)
                if turn % len(ALL) == 0:
                    samples.append(usage(leaders[0]))
            assert ev.read(port, "ok") == b"fallback"
        log.seek(0)
        lines = log.read().splitlines()
    assert lines.count(b"epoch") == lines.count(b"socket-reset") == stats[0].cancelled == total
    assert b"interrupt" not in lines and b"stale-result" in lines
    accepted = lines.count(b"accept-encoded")
    assert accepted >= cycles*(len(ALL)-1)*4
    assert lines.count(b"discard-encoded") == 3*accepted
    print("encoded operations", accepted, "rejected stale completions", 3*accepted)
    print("negotiated CPU interruption, worker samples", samples, flush=True)
    assert len(samples[0]) == 4 and all(sample.keys() == samples[0].keys() for sample in samples)
    for pid in samples[0]:
        fds, maps, rx, rss = zip(*(sample[pid] for sample in samples))
        assert len(set(fds)) == len(set(rx)) == 1 and max(maps)-min(maps) <= 2
        assert max(rss)-min(rss) <= 8192
    assert image.read_bytes() == before and list(path.iterdir()) == [image]


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 5:
        raise SystemExit("private fixture helper requires Linux modules, DD sources, stock DD and output directory")
    capture(*map(Path, sys.argv[1:]))
