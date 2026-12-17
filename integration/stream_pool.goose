// Affinity is by Scriptw lane. Only messages cross address spaces. No
// encoder pointers are borrowed by the poll loop or another process.
import codecs.stream;
import codecs.brotli;
import codecs.zstd;
import dd_encoding;

const ENCODE_CANCEL: i64 = -6;
struct Stream0 { part: EncodeJob }
struct Stream1 { part: EncodeJob }

fn send_part(lane: i64, part: const EncodeJob&) {
    assert(lane >= 0 && lane < 2 && part.bytes.len <= MODULE_PART);
    if lane == 0 { assert(qput(Stream0 { copy(part) })); }
    else { assert(qput(Stream1 { copy(part) })); }
}

fn receive_part(lane: i64) -> EncodeJob {
    if lane == 0 { let msg = qget<Stream0>(); return msg.part; }
    let msg = qget<Stream1>();
    return msg.part;
}

// At most one unacknowledged chunk per active fetch. The worker retains
// the stream until terminal input or explicit cancellation in FIFO order.
fn encode_series<T>(lane: i64, first: const EncodeJob&, state: T&) {
    var job = copy(first);
    loop {
        assert(job.handle == first.handle && job.codec == first.codec);
        if job.slot == ENCODE_CANCEL { return; }
        assert(job.slot == ENCODE_END || job.slot == lane);
        var done = Encoded { sid: job.sid, slot: job.slot, conn: job.conn, handle: job.handle, size: job.bytes.len, .. };
        encode_work(job, done, state, false);
        assert(done.wire.len < 64000);
        if !done.failed && job.slot != ENCODE_END { done.encoder = lane+1; }
        let last = done.failed || job.slot == ENCODE_END;
        assert(qput(done));
        dd_notify();
        if last { return; }
        job = receive_part(lane);
        assert(job.encoder == lane+1);
    }
}

thread_fn stream_worker(lane: i64) {
    loop {
        let first = receive_part(lane);
        if first.slot == ENCODE_STOP { break; }
        assert(first.encoder == 0);
        if first.codec == codecs::BR {
            var state = codecs::Brotli {};
            encode_series(lane,first,state);
        } else if first.codec == codecs::ZSTD {
            var state = codecs::zstd();
            encode_series(lane,first,state);
        } else {
            assert(first.codec == codecs::GZIP || first.codec == codecs::ZLIB);
            var state = codecs::encoder(first.codec);
            encode_series(lane,first,state);
        }
    }
}

fn cancel_series(lane: i64, job: FetchJob) {
    if job.encoder == 0 { return; }
    assert(job.encoder == lane+1);
    let cancel = EncodeJob { slot: ENCODE_CANCEL, handle: job.stream_handle,
        codec: job.codec, encoder: job.encoder, .. };
    send_part(lane,cancel);
}

fn start_pool() {
    assert(SCRIPTW_SLOTS == 2);
    qlimit<Encoded>(ENCODE_LIMIT);
    for lane in SCRIPTW_SLOTS {
        let worker = thread_spawn(stream_worker,lane);
        assert(worker >= 0);
        g_encoding.threads.push(worker);
    }
}

fn stop_pool() {
    assert(g_encoding.pending == 0 && g_encoding.reserved == 0);
    for owner in outstanding { assert(owner.sid == 0); }
    let stop = EncodeJob { slot: ENCODE_STOP, .. };
    for lane in SCRIPTW_SLOTS { send_part(lane,stop); }
    for worker in g_encoding.threads { thread_wait(worker); }
}

// A terminal encode may outlive the guest lane. Keep one owner per
// pending encoder operation, including the final trailer. An old result
// must not consume the reservation of a later operation on the same fd.
struct EncodeOwner {
    sid: i64 = 0,
    slot: i64 = 0,
    conn: i64 = 0,
    handle: i64 = 0,
}
var encode_serial: i64 = 0;
var outstanding: EncodeOwner[16] = [EncodeOwner {};16];

fn issue_encode(work: EncodeJob&) {
    assert(encode_serial < 9223372036854775807 && outstanding.len == ENCODE_LIMIT);
    for owner,i in outstanding {
        if owner.sid != 0 { continue; }
        encode_serial += 1;
        work.sid = encode_serial;
        outstanding[i] = EncodeOwner { work.sid,work.slot,work.conn,work.handle };
        return;
    }
    assert(false);
}

fn accept_encoded(done: const Encoded&) -> bool {
    if done.sid <= 0 { return false; }
    for owner,i in outstanding {
        if owner.sid != done.sid { continue; }
        if owner.slot != done.slot || owner.conn != done.conn || owner.handle != done.handle { return false; }
        outstanding[i] = EncodeOwner {};
        return true;
    }
    return false;
}
