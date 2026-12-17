"""C36. Required L32 native host, isolated from the pinned C34 producer."""
from pathlib import Path
import sys
import tempfile

import stream_barrier
from consumer import DD
from guest_stream import select_server
from test_guest_stream import verify
from test_transport import prerequisites
from worker_host import archive_linux

NATIVE = "c9bf7c263cd6fcb88248c93b89560baeebe230a5"


def build_native(work, checkout, *, instrument, sqlite=None, revision=NATIVE, committed=False, routed=False):
    prerequisites(checkout)
    linux = archive_linux(work, checkout, revision)
    sys.path.insert(0, str(linux / "integration"))
    import test_event as ev
    import native_audit
    if ev.dd.REV != DD or ev.dd.ROOT != linux or native_audit.ROOT != linux:
        raise ValueError("native selector pin mismatch")

    def select(module, src):
        entry = select_server(module, src, native=True, sqlite=sqlite, committed=committed, routed=routed)
        instrument(entry)
        return entry

    build = work / "native"
    build.mkdir()
    elf = native_audit.compile_and_audit(build, event=True, event_stage=select)
    return ev, elf, ev.javascript(build)


if __name__ == "__main__":
    if len(sys.argv) < 2 or sys.argv[1:-1] not in ([], ["--routed"], ["--single"]) or not __debug__:
        raise SystemExit("REQUIRED usage: python3 integration/test_native_stream.py [--routed|--single] ../goose-linux")
    with tempfile.TemporaryDirectory() as tmp:
        from test_owner import LINUX
        single = "--single" in sys.argv
        routed = single or "--routed" in sys.argv
        def instrument(entry):
            if single:
                from pool_trial import single as one_worker
                one_worker(entry)
            stream_barrier.install(entry)
        verify(*build_native(Path(tmp), Path(sys.argv[-1]).resolve(), instrument=instrument,
                             revision=LINUX if routed else NATIVE, routed=routed), expected=3 if single else 4)
