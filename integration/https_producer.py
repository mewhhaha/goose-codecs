"""C34. Export bounded raw HTTP/1.1 records for an independent TLS peer."""
from hashlib import sha256
import io
import json
from pathlib import Path
import sys
import tempfile

from consumer import DD
from guest_stream import stage
from test_guest_stream import ALL, decoded, headers, part
from test_transport import prerequisites
from worker_host import LINUX


GUEST = "fcb77302a99ed82e933e2d2eed051d3b162d93a22e285537cead398727f6c21d"
LIMIT = 320 * 1024


class Capture:
    def __init__(self, wire):
        self.wire = wire

    def makefile(self, mode):
        assert mode == "rb"
        return io.BytesIO(self.wire)


def capture(ev, port, route, mode, expected):
    body = ev.BLOCK if route == "bulk" else b""
    with ev.request(port, route, mode, body) as sock, sock.makefile("rb") as reader:
        wire = reader.read(LIMIT + 1)
        assert 0 < len(wire) <= LIMIT
    complete = route != "broken"
    with ev.response(Capture(wire)) as r:
        headers(r, mode)
        chunks = [part(r) for _ in expected]
        if complete:
            last = part(r)
            if last:
                chunks.append(last)
                assert not part(r)
        assert not r.fp.read(1), "trailing response bytes"
        plain = decoded(mode, chunks, complete)
        assert plain == expected + [b""]*(len(chunks)-len(expected))
    return wire


def export(ev, elf, source, dest):
    assert sha256(source).hexdigest() == GUEST
    cases = {"stream": [ev.FIRST, ev.TAIL], "bulk": [ev.BLOCK]*8, "broken": [b"partial"]}
    records = []
    with ev.server(elf, source, len(cases)*len(ALL)) as (port, stats):
        for route, chunks in cases.items():
            digest = sha256(b"".join(chunks)).hexdigest()
            for mode in ALL:
                wire = capture(ev, port, route, mode, chunks)
                name = route + "." + mode + ".http"
                (dest / name).write_bytes(wire)
                records.append(dict(file=name, route=route, coding=mode, complete=route != "broken",
                                    wire_sha256=sha256(wire).hexdigest(), decoded_sha256=digest))
    assert stats[0].peak <= 65536
    manifest = dict(version=1, dd=DD, linux=LINUX, guest_sha256=GUEST, records=records)
    data = (json.dumps(manifest, indent=2)+"\n").encode()
    assert sha256(data).hexdigest() == "52471696d3ae683c596d7940b6c2d666829f5ce79c649e256cbddb0216540b5b"
    (dest / "manifest.json").write_bytes(data)


def main():
    if len(sys.argv) != 3 or not __debug__:
        raise SystemExit("REQUIRED usage: python3 integration/https_producer.py ../goose-linux NEW_DIRECTORY")
    linux, dest = (Path(p).absolute() for p in sys.argv[1:])
    prerequisites(linux)
    if dest.exists() or dest.is_symlink():
        raise SystemExit("destination must be new")
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp, tempfile.TemporaryDirectory() as work:
        ev, entry, source = stage(Path(work), linux)
        ev.audit(entry, lambda elf: export(ev, elf, source, Path(tmp)), large_host=True)
        Path(tmp).rename(dest)


if __name__ == "__main__":
    main()
