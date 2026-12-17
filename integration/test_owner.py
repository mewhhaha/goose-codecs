"""Pinned DD job and owner-route tests with stock decoding."""
from pathlib import Path
import random
import subprocess
import sys
import tempfile

from consumer import ROOT,DD
from worker_host import archive_linux
from test_workers import stock, chunk
import dd_owner

LINUX = "5e710baf615d9a952e5b0ee79dc5b69b424b8e49"


def verify(elf):
    raw = random.Random(322).randbytes(270123)
    p = subprocess.run([elf],input=raw,capture_output=True,timeout=40)
    assert p.returncode == 0 and not p.stderr, (p.returncode,len(p.stdout),p.stderr[:300])
    wire = p.stdout
    for mode in ("br","zstd","gzip","deflate"):
        parts = []
        while not wire.startswith(b"0\r\n\r\n"):
            part,wire = chunk(wire)
            parts.append(part)
        wire = wire[5:]
        assert stock(mode,parts) == [raw,raw]
        header,wire = wire.split(b"\r\n\r\n",1)
        fields = dict(row.lower().split(b": ",1) for row in header.split(b"\r\n")[1:])
        assert header.startswith(b"HTTP/1.1 200 ") and fields[b"content-encoding"] == mode.encode()
        assert fields[b"x-probe"] == b"exact"
        size = int(fields[b"content-length"])
        assert stock(mode,[wire[:size]]) == [raw]
        wire = wire[size:]
    assert not wire


def probe(checkout, name, verifier):
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        linux = archive_linux(work, checkout, LINUX)
        sys.path.insert(0,str(linux/"integration"))
        import dd
        import native_audit
        from audit import audit
        assert dd.REV == DD and dd.ROOT == linux
        src = dd.unpack_dd(work)/"src"
        dd.install_tcp(src)
        dd_owner.install(src)
        path = src/name
        path.write_text((ROOT/"integration/owner_io.goose").read_text()+
                        (ROOT/"integration"/name).read_text())
        audit(path,verifier)


if __name__ == "__main__":
    if len(sys.argv) != 2 or not __debug__:
        raise SystemExit("REQUIRED usage: python3 integration/test_owner.py ../goose-linux")
    probe(Path(sys.argv[1]).resolve(),"owner_probe.goose",verify)
