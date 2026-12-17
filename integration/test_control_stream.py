"""C43. Negotiated streaming from the DD SQL owner's committed restore frames."""
from contextlib import closing
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile

import test_live_generation as live
from test_native_stream import build_native

HOST = "1aaea971e3938ceca8de0ea846e52840716103a8"
OWNER = "2bb7bbe4db518ec5ca0e2b5360866fad23d6e736"


def verify(linux, server, control, oracle, workers):
    sys.path.insert(0, str(linux/"integration"))
    import test_persistent

    with closing(sqlite3.connect(":memory:")) as db:
        assert db.execute("SELECT sqlite_source_id()").fetchone() == (live.SQLITE,)
    for mode in live.ALL:
        transitions = []
        observed = []

        def switch(host, old, new, pending):
            live.cross(host, old, new, pending, mode, workers=workers)
            transitions.append((old,new))

        def inspect(host, active, version):
            assert not live.counters(host.proc.pid)
            live.shared_counter(active, workers)
            live.stream(host.port,mode,version)
            observed.append(version)

        test_persistent.verify(server,control,oracle,transition=switch,workers=workers,inspect=inspect)
        assert transitions == [(b"one",b"two"),(b"two",b"one")]
        assert observed == [b"one",b"two",b"two",b"two",b"one",b"one"]
        print("verified committed native frames",mode,flush=True)


def main(checkout, sqlite, oracle, release, core):
    def install(entry):
        import generation
        generation.install(entry, committed=True, core=core)

    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        ev, server, _ = build_native(work,checkout,instrument=install,revision=HOST,committed=True)
        linux = ev.dd.ROOT
        import test_control_owner as owner
        if owner.sql_registration.OWNER != OWNER:
            raise ValueError("review Linux SQL registration")
        source = work/"control"
        source.mkdir()
        control = owner.build(source,sqlite)
        subprocess.run(["bash","-ec",'source scripts/reference.sh && "$@"',"gate",
                        sys.executable,"-B","-u",Path(__file__).resolve(),"--oracle",
                        linux,server,control,oracle,"3" if core else "4"],cwd=source,timeout=300,check=True)
        if release:
            # Never substitute the scoped server for an upstream executable.
            p = subprocess.run([sys.executable,linux/"integration/full_dd_native.py",sqlite],
                               cwd=linux,timeout=480)
            if p.returncode:
                raise SystemExit(p.returncode)
            raise SystemExit("Full server now links. Require full native end-to-end replay before release.")
        print("::notice::C43 composed route gate only. Full DD launch NOT RUN.")


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("assertions required")
    if len(sys.argv) == 7 and sys.argv[1] == "--oracle" and sys.argv[6] in ("3", "4"):
        verify(*map(Path,sys.argv[2:6]), workers=int(sys.argv[6]))
    elif len(sys.argv) >= 4 and sys.argv[1:-3] in ([], ["--release"], ["--core"], ["--release", "--core"]):
        main(*(Path(p).resolve() for p in sys.argv[-3:]),
             release="--release" in sys.argv[1:-3], core="--core" in sys.argv[1:-3])
    else:
        raise SystemExit("REQUIRED usage: python3 integration/test_control_stream.py [--release] [--core] ../goose-linux ../goose-sqlite /path/to/stock/dd_server")
