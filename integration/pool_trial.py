"""Stage one process owning both tables in a disposable DD build."""
from dd_owner import replace,cut


def single(entry):
    path = entry.parent/"dd_encoding.goose"
    s = path.read_text()
    s = cut(s,"    if lane == 0 { assert(qput(LeftInbox","fn run_frame(", """    assert(lane == frame.id%2);
    assert(qput(LeftInbox { copy(frame) }));
}

""")
    work = s[s.index("        let i = (frame.id%ENCODE_LIMIT)/2;"):s.index("    }\n    for i in slots.len")]
    s = cut(s,"thread_fn encoding_worker(lane: i64)", "fn start_pool()", """fn serve(frame: EncodeFrame&, state: codecs::Owner&, slots: OwnerSlot[8]&, pool: Pages&) {
"""+work.replace("continue;","return;")+"""}

thread_fn encoding_worker(lane: i64) {
    assert(lane == 0);
    var left = codecs::Owner {};
    var right = codecs::Owner {};
    var a: OwnerSlot[8] = [OwnerSlot {};8];
    var b: OwnerSlot[8] = [OwnerSlot {};8];
    var pool = Pages {};
    loop {
        let m = qget<LeftInbox>();
        var frame = copy(m.frame);
        if frame.op == STOP_OWNER { break; }
        assert(frame.id > 0);
        if frame.id%2 == 0 { serve(frame,left,a,pool); }
        else { serve(frame,right,b,pool); }
    }
    for i in a.len {
        assert(a[i].id == 0 && left.kind[i] == 0);
        assert(b[i].id == 0 && right.kind[i] == 0);
    }
}

""")
    s = replace(s, "    for lane in 2 {\n", "    for lane in 1 {\n")
    s = replace(s, "    for lane in 2 { send_frame(lane,stop); }", "    send_frame(0,stop);")
    path.write_text(s)
