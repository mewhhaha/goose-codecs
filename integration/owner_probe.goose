import codecs.owner;

// The new result path must preserve the fixed-slice interface's bytes
// including empty flushes and both sides of the 32 KiB input boundary.
fn compare_outputs(raw: const u8[:]) {
    var fixed = codecs::Owner {};
    var owned = codecs::Owner {};
    var wire: u8[>..] = [];
    var buffer: u8[>..] = [];
    buffer.resize(400000,0);
    let lengths: i64[8] = [1,32767,0,32768,32769,257,61441,0];
    for kind in 1..5 {
        for pass in 2 {
            assert(codecs::encoder_new(fixed,0,kind));
            assert(codecs::encoder_new(owned,0,kind));
            var pos = 0;
            for n,i in lengths {
                let input = raw[pos..pos+n];
                let end = i+1 == lengths.len;
                let k = codecs::encoder_write(fixed,0,input,buffer[..],end);
                let m = codecs::encoder_write_owned(owned,0,input,wire,buffer.len,end);
                assert(k >= 0 && k == m && m == wire.len && buffer[..k] == wire[..]);
                assert(fixed.kind[0] == owned.kind[0]);
                pos += n;
            }
        }
        for n in [32767,32769] {
            assert(codecs::encoder_new(owned,0,kind));
            assert(codecs::encoder_write_owned(owned,0,raw[..n],wire,1,false) < 0);
            assert(owned.kind[0] == 0 && wire.len == 0);
            assert(codecs::encoder_write_owned(owned,0,raw[..n],wire,buffer.len,true) < 0);
        }
    }
}

fn saturated(fd: i64) {
    var tokens: i64[16] = [0;16];
    for round in 8 {
        for i in ENCODE_LIMIT {
            var job = EncodeJob { slot: i%8, conn: i, handle: round*32+i, codec: 3, .. };
            job.bytes.append("test");
            assert(submit_encoding(job));
        }
        let extra_job = EncodeJob { slot: 0, codec: 3, .. };
        assert(!submit_encoding(extra_job));
        for _ in ENCODE_LIMIT {
            let done = receive(fd);
            assert(done.encoder > 0 && !done.failed && done.handle == round*32+done.conn);
            let old = tokens[done.conn];
            assert(done.encoder > old);
            if old != 0 {
                encoder_drop(old);
                let stale = WireFrame { id: old, step: 0, op: COMPLETE, .. };
                var ignored = Encoded { slot: 0, conn: 0, handle: 0, .. };
                assert(!receive_wire(routes[old%ENCODE_LIMIT],stale,ignored));
            }
            tokens[done.conn] = done.encoder;
        }
        for i in ENCODE_LIMIT {
            var wrong = EncodeJob { slot: i%8, conn: i, handle: round*32+i+1, codec: 3, encoder: tokens[i], .. };
            assert(!submit_encoding(wrong));
            wrong.handle--;
            wrong.slot = (i+1)%8;
            assert(!submit_encoding(wrong));
            encoder_drop(tokens[i]);
            encoder_drop(tokens[i]);
        }
    }
}

// Sparse routing is independent of writer ownership. Keep a live gzip
// stream in a high slot through drop, error and reuse of a second slot.
fn sparse_writers(raw: const u8[:]) {
    var state = codecs::Owner {};
    var control = codecs::Owner {};
    var a: u8[>..] = [];
    var b: u8[>..] = [];
    var other: u8[>..] = [];
    for i in [7,3,6,1,5,0,4,2] {
        assert(codecs::encoder_new(state,i,3));
        assert(state.def.len == 1 && state.writer[i] == 0);
        codecs::encoder_drop(state,i);
    }
    assert(codecs::encoder_new(state,7,3));
    assert(codecs::encoder_new(control,0,3));
    for i in 7 {
        let start = 32768*i;
        let part = raw[start..start+32768];
        assert(codecs::encoder_new(state,i,4));
        assert(state.def.len == 2 && state.writer[i] == 1);
        assert(!codecs::encoder_new(state,i,3));
        assert(codecs::encoder_write_owned(state,7,part,a,400000,i == 6) >= 0);
        assert(codecs::encoder_write_owned(control,0,part,b,400000,i == 6) >= 0);
        assert(a[..] == b[..]);
        if i%2 == 0 {
            assert(codecs::encoder_write_owned(state,i,part,other,1,false) < 0);
        } else {
            assert(codecs::encoder_write_owned(state,i,part,other,400000,false) > 0);
            codecs::encoder_drop(state,i);
        }
        assert(state.writer[i] < 0);
    }
    assert(state.writer[7] < 0);
    for i in 8 { assert(codecs::encoder_new(state,i,3)); }
    assert(state.def.len == 8);
    for i in 8 {
        assert(state.writer[i] == i);
        codecs::encoder_drop(state,i);
    }
}

fn main() {
    let fd = completion::descriptor();
    assert(fd >= 0);
    start_pool();
    var raw: u8[>..] = [];
    while read_stdin(raw,1048576) {}
    assert(raw.len == 270123);
    compare_outputs(raw);
    sparse_writers(raw);
    saturated(fd);
    for kind in 1..5 {
        var job = EncodeJob { sid: 12, slot: ENCODE_JS_PART, conn: 1, handle: 77, codec: kind, .. };
        job.bytes.append(raw);
        assert(submit_encoding(job));
        let part = receive(fd);
        assert(part.sid == 12 && !part.failed && part.encoder > 0);
        write_stdout(part.wire);
        job.encoder = part.encoder;
        job.slot = ENCODE_JS_END;
        assert(submit_encoding(job));
        assert(!submit_encoding(job));
        encoder_drop(part.encoder);
        let last = receive(fd);
        assert(!last.failed && last.encoder == 0);
        write_stdout(last.wire);
        var buffer = EncodeJob { conn: 2, handle: 4, codec: kind, required: true, .. };
        buffer.bytes.append("x-probe: exact\n");
        buffer.offset = buffer.bytes.len;
        buffer.bytes.append(raw);
        assert(submit_encoding(buffer));
        let reply = receive(fd);
        assert(reply.slot == ENCODE_BODY && reply.encoder == 0 && reply.size == buffer.bytes.len && !reply.failed);
        write_stdout(reply.wire);
        assert(!submit_encoding(job));
    }
    var too_big = EncodeJob { slot: 0, conn: 1, handle: 5, codec: 3, .. };
    too_big.bytes.append("first");
    assert(submit_encoding(too_big));
    let open = receive(fd);
    too_big.encoder = open.encoder;
    too_big.bytes.resize(ENCODE_BYTES+1,0);
    assert(submit_encoding(too_big));
    let failed = receive(fd);
    assert(failed.failed && failed.wire.len == 0 && failed.encoder == 0);
    assert(!submit_encoding(too_big));
    stop_pool();
    assert(completion::shutdown() == 0);
}
