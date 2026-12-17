"""C32. Restore and stream both versions of a real stock DD deployment."""
from pathlib import Path
import subprocess
import sys
import tempfile


def capture(lib, src, stock, root):
    # Only the stock side runs under the pinned SQLite reference library.
    sys.path.insert(0, str(lib))
    from test_handoff import snapshots
    count = 0
    for image, expected in snapshots(src, stock):
        assert expected in (b"first-version", b"second-version")
        dest = root / expected.decode()
        dest.mkdir()
        (dest / "control.db").write_bytes(image.read_bytes())
        count += 1
    assert count == 2


def snapshots(ev, src, stock, work):
    subprocess.run(["bash", "-ec", 'source scripts/reference.sh && /usr/bin/python3 -B "$@"',
                    "gate", Path(__file__).resolve(), "--capture", ev.dd.ROOT / "integration",
                    src, stock, work], cwd=src, check=True, timeout=120)
    for version in ("second-version", "first-version"):
        if not (work / version / "control.db").is_file():
            raise AssertionError("missing stock backup")


def verify(ev, elf, src, stock, work):
    from test_guest_stream import ALL, incremental, slow, broken, cancel
    snapshots(ev, src, stock, work)
    for version in ("second-version", "first-version"):
        path = work / version
        image = path / "control.db"
        before = image.read_bytes()
        with ev.server(elf, b"", 11, cwd=path) as (port, stats):
            assert ev.read(port, "ok") == version.encode()
            ev.read(port, "stream", 404, host="internal.example.com", encoding="br")
            for mode in ALL:
                print(version, mode, incremental(ev, port, mode), flush=True)
            slow(ev, port, "zstd")
            broken(ev, port, "gzip")
            cancel(ev, port, "br")
        result, = stats
        assert result.waits and result.parallel >= 2 and result.cancelled
        assert image.read_bytes() == before and list(path.iterdir()) == [image]


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Python assertions required")
    if len(sys.argv) == 6 and sys.argv[1] == "--capture":
        capture(*map(Path, sys.argv[2:]))
    elif len(sys.argv) == 4:
        from guest_stream import stage
        from test_transport import prerequisites
        linux, sqlite, stock = (Path(p).resolve() for p in sys.argv[1:])
        prerequisites(linux)
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            ev, entry, _ = stage(work, linux, sqlite=sqlite)
            ev.audit(entry, lambda elf: verify(ev, elf, entry.parent, stock, work), large_host=True)
    else:
        raise SystemExit("REQUIRED usage: python3 integration/test_restored.py ../goose-linux ../goose-sqlite /path/to/stock/dd_server")
