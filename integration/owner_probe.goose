import std;
import os;
import dd_encoding;
import linux.completion;
import linux.poll;

fn receive(fd: i64) -> Encoded {
    loop {
        assert(completion::descriptor() == fd);
        let done,ok = poll_encoding();
        if ok { return done; }
        assert(linux::wait_one(fd,linux::READ,5000) == linux::READ);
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

fn main() {
    let fd = completion::descriptor();
    assert(fd >= 0);
    start_pool();
    var raw: u8[>..] = [];
    while read_stdin(raw,1048576) {}
    assert(raw.len == 270123);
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
