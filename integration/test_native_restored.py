"""C37. Native DD guest, stock control backups and incremental encoding."""
from pathlib import Path
import sys
import tempfile

from test_native_stream import build_native
from test_restored import verify
import reset_stream


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 4:
        raise SystemExit("REQUIRED usage: python3 integration/test_native_restored.py ../goose-linux ../goose-sqlite /path/to/stock/dd_server")
    linux, sqlite, stock = (Path(p).resolve() for p in sys.argv[1:])
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        ev, elf, _ = build_native(work, linux, sqlite=sqlite, instrument=reset_stream.instrument)
        verify(ev, elf, work/"native/fixture/server", stock, work)
        reset_stream.verify(ev, elf, work/"native/fixture/server", stock, work)
