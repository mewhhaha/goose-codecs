"""C29. Real DD JS stream production, decoder visibility and cancellation."""
import http.client
import os
from pathlib import Path
import socket
import struct
import tempfile
import time

from guest_stream import stage
from test_transport import paired
from test_workers import MODES, stock

ALL = ("identity", *MODES)


def part(r):
    line = r.fp.readline(64)
    if not line:
        raise http.client.IncompleteRead(b"")
    assert line.endswith(b"\r\n")
    size = int(line, 16)
    assert 0 <= size <= 65536
    data = r.fp.read(size)
    assert len(data) == size and r.fp.read(2) == b"\r\n"
    return data


def decoded(mode, chunks, complete):
    return chunks if mode == "identity" else stock(mode, chunks, complete)


def headers(r, mode):
    assert r.chunked and r.getheader("Content-Length") is None
    assert r.getheader("Content-Encoding", "identity") == mode
    assert "accept-encoding" in r.getheader("Vary", "").lower()


def incremental(ev, port, mode, accept=None):
    start = time.perf_counter()
    with ev.request(port, "stream", accept or mode) as s, ev.response(s) as r:
        headers(r, mode)
        assert r.getheader("X-Stream") == "yes"
        first = part(r)
        assert decoded(mode, [first], False) == [ev.FIRST]
        visible = time.perf_counter()
        tail = part(r)
        observed = time.perf_counter()
        if observed-visible < .07:
            detail = (f"{mode} first {1000*(visible-start):.2f} ms, "
                      f"gap {1000*(observed-visible):.2f} ms below 70 ms")
            print("::warning::" + detail, flush=True)
            if os.environ.get("GOOSE_REQUIRE_TIMING", "0") != "0":
                raise AssertionError(detail)
        chunks = [first, tail]
        while data := part(r):
            chunks.append(data)
            assert len(chunks) <= 3
        assert decoded(mode, chunks, True) == [ev.FIRST, ev.TAIL]+[b""]*(len(chunks)-2)
    return round(1000*(visible-start), 2), round(1000*(observed-visible), 2), sum(map(len, chunks))


def slow(ev, port, mode):
    # Hold a tiny receive window while a second guest uses the same permit.
    with ev.request(port, "bulk", mode, ev.BLOCK, slow=True) as s, ev.response(s) as r:
        headers(r, mode)
        time.sleep(.25)
        incremental(ev, port, mode)
        chunks = []
        while data := part(r):
            chunks.append(data)
            assert len(chunks) <= 9
            time.sleep(.015)
        assert decoded(mode, chunks, True) == [ev.BLOCK]*8+[b""]*(len(chunks)-8)


def broken(ev, port, mode):
    with ev.request(port, "broken", mode) as s, ev.response(s) as r:
        headers(r, mode)
        data = part(r)
        assert decoded(mode, [data], False) == [b"partial"]
        assert not r.fp.read(1), "failure sent trailer, second response or chunk end"


def cancel(ev, port, mode):
    with ev.request(port, "bulk", mode, ev.BLOCK, slow=True) as s, ev.response(s) as r:
        headers(r, mode)
        assert r.read(1)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))


def verify_abort(ev, elf, source, expected):
    class Aborted(Exception):
        pass

    # Stop the harness with an open response. Check both guest workers
    # and the stream encoder workers, independent of normal joins.
    joined = []
    try:
        with ev.server(elf, source, 2, reaped=joined) as (port, _):
            with ev.request(port, "bulk", "br", ev.BLOCK, slow=True) as s, ev.response(s) as r:
                headers(r, "br")
                assert r.read(1)
                raise Aborted
    except Aborted:
        assert joined == [expected], joined
        print("aborted harness reaped",expected,"workers", flush=True)


def verify(ev, elf, source, *, expected=4):
    import stream_barrier
    stream_barrier.verify(ev, elf, source)
    verify_abort(ev, elf, source, expected)
    for mode in ALL:
        with ev.server(elf, source, 6) as (port, result):
            print(mode, "first ms, gap ms, coded bytes", incremental(ev, port, mode), flush=True)
            slow(ev, port, mode)
            broken(ev, port, mode)
            cancel(ev, port, mode)
            incremental(ev, port, mode)
        stats, = result
        assert stats.waits and stats.parallel >= 2 and stats.cancelled
        assert 0 < stats.peak <= 65536
    with ev.server(elf, source, 3) as (port, result):
        ev.read(port, "stream", 406, encoding="identity;q=0, *;q=0")
        incremental(ev, port, "zstd", "gzip;q=0.4, zstd")
        incremental(ev, port, "gzip", "br;q=0, gzip")
    # Two simultaneously blocked lanes. Deadlines must cancel the parked
    # producers and release both codec reservations before the next request.
    for first, second in [("gzip", "deflate"), ("br", "zstd")]:
        with ev.server(elf, source, 3, 4000) as (port, result):
            with ev.request(port, "bulk", first, ev.BLOCK, slow=True) as a, \
                 ev.request(port, "bulk", second, ev.BLOCK, slow=True) as b, \
                 ev.response(a) as x, ev.response(b) as y:
                headers(x, first)
                headers(y, second)
                time.sleep(4.2)
                for r in (x, y):
                    try:
                        r.read()
                    except http.client.IncompleteRead:
                        pass
                    else:
                        raise AssertionError("expired response finished")
            incremental(ev, port, first)
        stats, = result
        assert stats.waits >= 2 and stats.cancelled >= 2 and stats.parallel >= 2


def main():
    checkout = paired("C29")
    if not checkout:
        return
    with tempfile.TemporaryDirectory() as tmp:
        ev, entry, source = stage(Path(tmp), checkout)
        import stream_barrier
        stream_barrier.install(entry)
        ev.audit(entry, lambda elf: verify(ev, elf, source), large_host=True)


if __name__ == "__main__":
    main()
