"""Pair the pinned DD public server loop with lane-owned codec workers."""
import sys
from consumer import DD, ROOT, install_codecs
from worker_host import LINUX, archive_linux


def stage(work, checkout, *, sqlite=None, revision=LINUX):
    linux = archive_linux(work, checkout, revision)
    sys.path.insert(0, str(linux / "integration"))
    import test_event as ev
    if ev.dd.REV != DD or ev.dd.ROOT != linux:
        raise ValueError("DD or private host revision mismatch")
    src = ev.full_dd.sources(work)
    ev.dd.install_tcp(src)
    return ev, select_server(ev, src, sqlite=sqlite), ev.javascript(work)


def select_server(ev, src, *, sqlite=None, native=False, committed=False, routed=False, provider=None):
    from event_loop import stage as server, block, cut, replace
    dd = (src / "dd_encoding.goose").read_text()

    def scheduler(s):
        # Keep the consumer's asynchronous reservation, accounting, job
        # and completion code. Place each whole stream on one worker.
        pool = block(dd, "struct EncodingPool", "fn encode_work")
        pool += block(dd, "fn reserve_encoding", "// Return true when the encoder")
        pool = cut(pool, "    if g_encoding.threads.len == 0", "    g_encoding.reserved += 1;")
        pool += block(dd, "fn queue_stream_encoding", "fn stop_encodings")
        pool = replace(pool, "fn queue_stream_encoding(slot:", "fn queue_stream_encoding(lane: i64, slot:")
        pool = replace(pool, "    assert(qput(work));", "    issue_encode(work);\n    send_part(lane,work);")
        pool = replace(pool, "        g_encoding.pending -= 1;",
                       "        if !accept_encoded(done) { continue; }\n        g_encoding.pending -= 1;")
        pool = cut(pool, "        if done.slot == ENCODE_JS_PART", "        if done.slot >= 0")
        pool = replace(pool, "                encoder_drop(done.encoder);",
                       """                if done.encoder != 0 {
                    var job = g_fetch.jobs[done.slot];
                    job.encoder = done.encoder;
                    cancel_series(done.slot,job);
                }""")
        pool = replace(pool, "        if done.slot == ENCODE_BODY { g_encoding.buffered -= done.size; }",
                       "        assert(done.slot == ENCODE_END);")
        s = replace(s, "encoder_drop(job.encoder);", "cancel_series(slot,job);")
        s = replace(s, "queue_stream_encoding(ENCODE_END,", "queue_stream_encoding(slot,ENCODE_END,")
        s = replace(s, "queue_stream_encoding(slot, job, data);", "queue_stream_encoding(slot,slot,job,data);")
        s = replace(s, "fn pump_fetches() {", "fn pump_fetches() {\n    pump_encodings();")
        return s + pool + (ROOT / "integration/stream_pool.goose").read_text()

    if routed:
        from dd_owner import install
        scheduler = (provider or install)(src)
    else:
        # C34 and its HTTPS consumer pin the original phase hooks.
        install_codecs(src)

    if committed:
        if not native or sqlite is not None:
            raise ValueError("committed routes require the native owner frame selector")
        import test_routes
        entry = test_routes.build(src, codecs=scheduler, native=True, committed=True)
    elif sqlite is None:
        if native:
            entry = server(src, ev.LOADER, codecs=scheduler, native=True)
        else:
            entry = server(src, ev.LOADER, codecs=scheduler)
    else:
        import test_routes
        test_routes.install_sqlite(src, sqlite)
        entry = test_routes.build(src, codecs=scheduler, native=True) if native else test_routes.build(src, codecs=scheduler)
    text = replace(entry.read_text(), "    init_fetches();", "    init_fetches();\n    start_pool();")
    entry.write_text(replace(text, "    script_shutdown();", "    stop_pool();\n    script_shutdown();"))
    return entry
