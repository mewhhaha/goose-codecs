"""C35. Test-only rendezvous on two real parked DD jobs."""
from pathlib import Path


def install(entry):
    from event_loop import replace
    # These controls exist only in the C29/C35 test binary. They never
    # participate in negotiation, submission, encoding or socket writes.
    text = entry.read_text() + Path(__file__).with_suffix(".goose").read_text()
    health = '    if (m == "GET" || is_head) && path == "/healthz" {'
    text = replace(text, health, '''    if m == "GET" && path == "/__arm" {
        assert(!held && !requested && !released);
        held = true;
        send_json(cidx,200,"1",false,false);
        return;
    }
    if m == "GET" && path == "/__release" {
        assert(held && !requested && !released);
        requested = true;
        send_json(cidx,200,"1",false,false);
        return;
    }
''' + health)
    timer = 'g_fetch.jobs[slot].wake = clock_ns() + delay * 1000000;'
    text = replace(text, timer, '''if held { g_fetch.jobs[slot].wake = g_fetch.jobs[slot].deadline; }
        else { ''' + timer + ' }')
    text = replace(text, "fn wake_fetches() {", "fn wake_fetches() {\n    release_pair();")
    text = replace(text, "    stop_pool();", "    assert(!held && !requested);\n    stop_pool();")
    entry.write_text(text)


def verify(ev, elf, source):
    from test_guest_stream import ALL, cancel, decoded, headers, part
    # Give the guest time to register its timer even on a busy machine.
    # The server checks the actual parked pair before waking it.
    assert source.count(b"}, 150);") == 1
    source = source.replace(b"}, 150);", b"}, 30000);")
    for mode in ALL:
        with ev.server(elf, source, 6) as (port, result):
            assert ev.read(port, "__arm") == b"1"
            cancel(ev, port, mode)
            assert ev.read(port, "ok") == b"fallback"
            with ev.request(port, "bulk", mode, ev.BLOCK, slow=True) as s, ev.response(s) as bulk:
                headers(bulk, mode)
                # Keep even the first data chunk unread. Later chunks can
                # compress to only a few bytes after a full-window match.
                chunks = []
                with ev.request(port, "stream", mode) as client, ev.response(client) as stream:
                    headers(stream, mode)
                    first = part(stream)
                    assert decoded(mode, [first], False) == [ev.FIRST]
                    # The tail cannot become runnable until the first
                    # chunk was decoded while the bulk client stopped.
                    assert ev.read(port, "__release") == b"1"
                    tail = [first]
                    while data := part(stream):
                        tail.append(data)
                        assert len(tail) <= 3
                    assert decoded(mode, tail, True) == [ev.FIRST, ev.TAIL]+[b""]*(len(tail)-2)
                while data := part(bulk):
                    chunks.append(data)
                    assert len(chunks) <= 9
                assert decoded(mode, chunks, True) == [ev.BLOCK]*8+[b""]*(len(chunks)-8)
        stats, = result
        assert stats.timers == 1 and stats.cancelled == 1 and stats.waits and stats.parallel
        print(mode, "verified parked writer, suspended timer, reset and release", flush=True)
