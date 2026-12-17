"""Use the same DD encoder provider in the real server, public loop and ABI probe."""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def replace(s, before, after):
    if s.count(before) != 1:
        raise ValueError(f"DD owner interface drift: {before!r}")
    return s.replace(before, after)


def cut(s, begin, end, value=""):
    i = s.index(begin)
    return replace(s, s[i:s.index(end, i+len(begin))], value)


def install(src, *, full=False):
    (src/"codecs").symlink_to(ROOT/"src/codecs")
    path = src/"dd_encoding.goose"
    s = path.read_text()
    policy = src/"http_encoding.goose"
    policy.write_text("import codecs.http;\n" + replace(policy.read_text(), "for i in 1..5 {",
        "for i in 1..5 {\n        if !codecs::http_available(i) { continue; }"))
    s = cut(s, "extern fn encoder_new", "const ENCODE_MIN")
    s = replace(s, "fn encode_work(job: const EncodeJob&, result: Encoded&)",
                "fn encode_work(job: const EncodeJob&, result: Encoded&, stream: codecs::Owner&, index: i64)")
    s = replace(s, "    let ctx = if job.encoder == 0 { encoder_new(job.codec) } else { job.encoder };",
                "    let ready = if job.encoder == 0 { codecs::encoder_new(stream,index,job.codec) } else { stream.kind[index] == job.codec };")
    s = replace(s,"    data.resize(body.len + body.len / 8 + 1024, 0);",
                "    let budget = body.len + body.len / 8 + 1024;")
    s = cut(s, "    let n = encoder_write", "    if job.slot == ENCODE_BODY",
            "    let n = if ready { codecs::encoder_write_owned(stream,index,body,data,budget,finish) } else { -1 };\n")
    s = cut(s, "thread_fn encoding_worker", "fn reserve_encoding", (ROOT/"integration/dd_owner.goose").read_text()+"\n")
    s = cut(s, "    if g_encoding.threads.len == 0", "    g_encoding.reserved += 1;",
            "    if g_encoding.threads.len == 0 { start_pool(); }\n")
    s = replace(s, "assert(qput(job));", "assert(submit_encoding(job));")
    s = replace(s, "assert(qput(work));", "assert(submit_encoding(work));")
    s = replace(s, "qpoll<Encoded>()", "poll_encoding()")
    s = cut(s, "    for _ in g_encoding.threads", "\n}", "    stop_pool();")
    if full:
        js = src/"dd_js_http.goose"
        js.write_text(replace(js.read_text(), "assert(qput(work));", "assert(submit_encoding(work));"))
        path.write_text(s)
        return
    service = s[:s.index("fn track_encoding")]
    for module in ("dd_conn","platform.tcp"):
        service = replace(service, f"import {module};\n", "")
    path.write_text(service)
    pump = s[s.index("fn track_encoding"):s.index("// Return true when the encoder")]
    pump += s[s.index("fn queue_stream_encoding"):s.index("fn stop_encodings")]
    pump = cut(pump,"        if done.slot == ENCODE_JS_PART", "        if done.slot >= 0")
    def scheduler(entry):
        entry = replace(entry,"fn pump_fetches() {","fn pump_fetches() {\n    pump_encodings();")
        return "import dd_encoding;\n"+entry+pump
    return scheduler
