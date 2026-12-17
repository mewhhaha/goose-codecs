// DD encoding service for forked executors. Only frames cross an inbox.
// A reservation owns one route until finish, cancellation or failure.
// One credit per operation bounds both directions under a stalled reader.
import codecs.owner;

const PART_BYTES: i64 = 49152;
const SEND_BODY: i64 = 0;
const PULL_WIRE: i64 = 1;
const DROP_STREAM: i64 = 2;
const STOP_OWNER: i64 = 3;
const MORE_INPUT: i64 = 4;
const MORE_OUTPUT: i64 = 5;
const COMPLETE: i64 = 6;
const REJECT_STREAM: i64 = 7;

struct EncodeFrame {
    id: i64, step: i64 = 0, op: i64 = SEND_BODY, total: i64 = 0,
    job: EncodeJob = EncodeJob {},
}
struct LeftInbox { frame: EncodeFrame }
struct RightInbox { frame: EncodeFrame }
struct WireFrame {
    id: i64, step: i64, op: i64, failed: bool = false, keep: bool = false,
    bytes: u8[>..] = [],
}
// Bounded page chains are used only for transfers exceeding a frame.
// Reuse pages across all slots instead of retaining each slot's peak.
struct PartPage { next: i64 = -1, data: u8[..49152] = [] }
struct Parts { first: i64 = -1, last: i64 = -1, size: i64 = 0 }
struct Pages { spare: i64 = -1, pages: PartPage[>..] = [] }

fn save_parts(pool: Pages&, parts: Parts&, bytes: const u8[:]) {
    var off: i64 = 0;
    while off < bytes.len {
        var i = pool.spare;
        if i < 0 {
            i = pool.pages.len;
            pool.pages.push(PartPage {});
        } else { pool.spare = pool.pages[i].next; }
        pool.pages[i].next = -1;
        let end = min(bytes.len,off+PART_BYTES);
        pool.pages[i].data.clear();
        pool.pages[i].data.append(bytes[off..end]);
        if parts.last < 0 { parts.first = i; }
        else { pool.pages[parts.last].next = i; }
        parts.last = i;
        parts.size += end-off;
        off = end;
    }
}

fn take_part(pool: Pages&, parts: Parts&, out: u8[>..]&) {
    let i = parts.first;
    assert(i >= 0);
    out.append(pool.pages[i].data);
    parts.size -= pool.pages[i].data.len;
    parts.first = pool.pages[i].next;
    if parts.first < 0 { parts.last = -1; }
    pool.pages[i].next = pool.spare;
    pool.spare = i;
}

struct OwnerSlot {
    id: i64 = 0, step: i64 = 0, total: i64 = 0, reading: bool = false,
    pending: Parts = Parts {},
}
struct Route {
    id: i64 = 0, step: i64 = 0, busy: bool = false, reading: bool = false,
    sid: i64 = 0, slot: i64 = 0, conn: i64 = 0, handle: i64 = 0,
    codec: i64 = 0, total: i64 = 0, pending: Parts = Parts {},
}
var routes: Route[16] = [Route {};16];
var transfers = Pages {};
var encode_sequence: i64 = 0;
var next_route: i64 = 0;

fn send_frame(lane: i64, frame: const EncodeFrame&) {
    assert(frame.job.bytes.len <= PART_BYTES);
    if lane == 0 { assert(qput(LeftInbox { copy(frame) })); }
    else { assert(lane == 1 && qput(RightInbox { copy(frame) })); }
}

fn receive_frame(lane: i64) -> EncodeFrame {
    if lane == 0 { let m = qget<LeftInbox>(); return copy(m.frame); }
    let m = qget<RightInbox>();
    return copy(m.frame);
}

fn run_frame(s: OwnerSlot&, state: codecs::Owner&, index: i64, pool: Pages&, f: EncodeFrame&) -> WireFrame {
    var reply = WireFrame { id: f.id, step: f.step, op: COMPLETE, .. };
    assert(f.step == s.step);
    if f.op == REJECT_STREAM {
        assert(f.step == 0 && s.id == f.job.encoder);
        codecs::encoder_drop(state,index);
        s = OwnerSlot {};
        reply.failed = true;
        return reply;
    }
    if f.op == PULL_WIRE {
        assert(s.id == f.id && s.reading);
        take_part(pool,s.pending,reply.bytes);
    } else {
        assert(f.op == SEND_BODY && f.total >= 0 && f.total <= ENCODE_BYTES && !s.reading);
        if f.step == 0 {
            assert(s.id == f.job.encoder && f.id > s.id);
            assert(s.id == 0 || state.kind[index] == f.job.codec);
            s.id = f.id;
            s.total = f.total;
        } else { assert(s.id == f.id && s.total == f.total); }
        assert(s.pending.size+f.job.bytes.len <= s.total);
        if s.pending.size+f.job.bytes.len < s.total {
            save_parts(pool,s.pending,f.job.bytes);
            reply.op = MORE_INPUT;
            s.step++;
            return reply;
        }
        var result = Encoded { slot: 0, conn: 0, handle: 0, .. };
        if f.step > 0 {
            let tail = copy(f.job.bytes);
            f.job.bytes.clear();
            while s.pending.size > 0 { take_part(pool,s.pending,f.job.bytes); }
            f.job.bytes.append(tail);
        }
        encode_work(f.job,result,state,index);
        reply.failed = result.failed;
        let n = min(PART_BYTES,result.wire.len);
        reply.bytes.append(result.wire[..n]);
        save_parts(pool,s.pending,result.wire[n..]);
        s.reading = true;
    }
    if s.pending.size > 0 {
        assert(!reply.failed);
        reply.op = MORE_OUTPUT;
        s.step++;
    } else {
        reply.keep = state.kind[index] != 0;
        s = OwnerSlot { id: if reply.keep { f.id } else { 0 }, .. };
    }
    return reply;
}

thread_fn encoding_worker(lane: i64) {
    var state = codecs::Owner {};
    var slots: OwnerSlot[8] = [OwnerSlot {};8];
    var pool = Pages {};
    loop {
        var frame = receive_frame(lane);
        if frame.op == STOP_OWNER { break; }
        assert(frame.id > 0 && frame.id%2 == lane);
        let i = (frame.id%ENCODE_LIMIT)/2;
        if frame.op == DROP_STREAM {
            assert(slots[i].id == frame.id && slots[i].step == 0);
            codecs::encoder_drop(state,i);
            slots[i] = OwnerSlot {};
            continue;
        }
        let result = run_frame(slots[i],state,i,pool,frame);
        assert(qput(result));
        dd_notify();
    }
    for i in slots.len { assert(slots[i].id == 0 && state.kind[i] == 0); }
}

fn start_pool() {
    assert(ENCODE_LIMIT == routes.len && g_encoding.threads.len == 0);
    qlimit<WireFrame>(ENCODE_LIMIT);
    for lane in 2 {
        let worker = thread_spawn(encoding_worker,lane);
        assert(worker >= 0);
        g_encoding.threads.push(worker);
    }
}

fn encoder_drop(ctx: i64) {
    if ctx <= 0 { return; }
    let i = ctx%ENCODE_LIMIT;
    if routes[i].id != ctx || routes[i].busy { return; }
    let drop = EncodeFrame { id: ctx, op: DROP_STREAM, .. };
    send_frame(i%2,drop);
    routes[i] = Route {};
}

fn stop_pool() {
    assert(g_encoding.pending == 0);
    for i in routes.len {
        assert(!routes[i].busy);
        encoder_drop(routes[i].id);
    }
    let stop = EncodeFrame { id: 0, op: STOP_OWNER, .. };
    for lane in 2 { send_frame(lane,stop); }
    for worker in g_encoding.threads { thread_wait(worker); }
    g_encoding.threads.clear();
}

fn submit_encoding(job: const EncodeJob&) -> bool {
    if job.encoder < 0 || job.offset < 0 || job.offset > job.bytes.len { return false; }
    var index: i64 = -1;
    if job.encoder != 0 {
        let i = job.encoder%ENCODE_LIMIT;
        if routes[i].id != job.encoder || routes[i].busy || routes[i].handle != job.handle ||
           routes[i].conn != job.conn || routes[i].codec != job.codec || routes[i].sid != job.sid { return false; }
        if routes[i].slot >= 0 {
            if job.slot != routes[i].slot && job.slot != ENCODE_END { return false; }
        } else if routes[i].slot != ENCODE_JS_PART ||
            (job.slot != ENCODE_JS_PART && job.slot != ENCODE_JS_END) { return false; }
        index = i;
    } else {
        for k in ENCODE_LIMIT {
            let i = (next_route+k)%ENCODE_LIMIT;
            if routes[i].id == 0 { index = i; break; }
        }
        if index < 0 { return false; }
        next_route = (index+1)%ENCODE_LIMIT;
    }
    assert(encode_sequence < 576460752303423487);
    encode_sequence++;
    let id = encode_sequence*ENCODE_LIMIT+index;
    routes[index] = Route { id: id, busy: true, sid: job.sid, slot: job.slot, conn: job.conn,
        handle: job.handle, codec: job.codec, total: job.bytes.len, .. };
    let n = min(PART_BYTES,job.bytes.len);
    var frame = EncodeFrame { id: id, total: job.bytes.len, .. };
    if job.bytes.len > ENCODE_BYTES {
        // A stream may have sent headers already. Return a failed
        // operation and drain its state without sending any input.
        frame.op = REJECT_STREAM;
        frame.job.encoder = job.encoder;
    } else if n == job.bytes.len { frame.job = copy(job); }
    else {
        // Metadata travels on the final fragment. The previous stream
        // token and codec must also be checked before accepting any data.
        frame.job.codec = job.codec;
        frame.job.encoder = job.encoder;
        frame.job.bytes.append(job.bytes[..n]);
        save_parts(transfers,routes[index].pending,job.bytes[n..]);
        save_header(index,job);
    }
    send_frame(id%2,frame);
    return true;
}

struct Header { status: i64 = 0, head: bool = false, keep: bool = false, vary: bool = false,
    required: bool = false, offset: i64 = 0, encoder: i64 = 0 }
var extra: Header[16] = [Header {};16];

fn save_header(i: i64, job: const EncodeJob&) {
    extra[i] = Header { job.status,job.head,job.keep,job.vary,job.required,job.offset,job.encoder };
}

fn receive_wire(r: Route&, frame: const WireFrame&, done: Encoded&) -> bool {
    if !r.busy || r.id != frame.id || r.step != frame.step { return false; }
    assert(frame.bytes.len <= PART_BYTES);
    let i = r.id%ENCODE_LIMIT;
    var next = EncodeFrame { id: r.id, step: r.step+1, total: r.total, .. };
    if frame.op == MORE_INPUT {
        assert(!r.reading && r.pending.size > 0);
        let h = extra[i];
        next.job = EncodeJob { sid: r.sid, slot: r.slot, conn: r.conn, handle: r.handle, codec: r.codec,
            encoder: h.encoder, status: h.status, head: h.head, keep: h.keep, vary: h.vary, required: h.required, offset: h.offset, .. };
        take_part(transfers,r.pending,next.job.bytes);
    } else {
        if !r.reading { assert(r.pending.size == 0); }
        r.reading = true;
        if frame.op == COMPLETE {
            done = Encoded { sid: r.sid, slot: r.slot, conn: r.conn, handle: r.handle,
                encoder: if frame.keep { r.id } else { 0 }, size: r.total, failed: frame.failed, .. };
            while r.pending.size > 0 { take_part(transfers,r.pending,done.wire); }
            done.wire.append(frame.bytes);
            if frame.keep { r.busy = false; } else { r = Route {}; }
            return true;
        }
        assert(frame.op == MORE_OUTPUT);
        save_parts(transfers,r.pending,frame.bytes);
        next.op = PULL_WIRE;
    }
    r.step++;
    send_frame(i%2,next);
    return false;
}

fn poll_encoding() -> Encoded, bool {
    var done = Encoded { slot: 0, conn: 0, handle: 0, .. };
    loop {
        let f, ok = qpoll<WireFrame>();
        if !ok { return copy(done),false; }
        if f.id > 0 && receive_wire(routes[f.id%ENCODE_LIMIT],f,done) { return copy(done),true; }
    }
}
