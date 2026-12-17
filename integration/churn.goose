// Stall after a full window. Each stream has independent metadata even
// when several 48 KiB pieces are outstanding on both owner processes.
fn churn(fd: i64, raw: const u8[:]) {
    var tokens: i64[16] = [0;16];
    for round in 24 {
        for i in ENCODE_LIMIT {
            var job = EncodeJob { sid: 11+i, slot: ENCODE_JS_PART, conn: i,
                handle: round*32+i, codec: 3, .. };
            job.bytes.push(i as! u8);
            job.bytes.append(raw);
            assert(submit_encoding(job));
        }
        let extra_job = EncodeJob { slot: 0, codec: 3, .. };
        assert(!submit_encoding(extra_job));
        var seen: bool[16] = [false;16];
        for _ in ENCODE_LIMIT {
            let result = receive(fd);
            let i = result.conn;
            assert(!seen[i] && result.handle == round*32+i && result.sid == 11+i);
            assert(result.encoder > tokens[i] && !result.failed && result.wire.len > raw.len);
            seen[i] = true;
            tokens[i] = result.encoder;
            if round == 23 {
                var prefix: u8[1] = [i as! u8];
                write_stdout(prefix);
                write_stdout(result.wire);
            }
        }
        // Every incomplete transfer has at most five overflow fragments.
        // At this barrier all overflow pages must be back on the free list.
        assert(transfers.pages.len == 5*ENCODE_LIMIT);
        var page = transfers.spare;
        for _ in transfers.pages.len {
            assert(page >= 0);
            page = transfers.pages[page].next;
        }
        assert(page == -1);
        for id in tokens { encoder_drop(id); }
        if round == 7 || round == 15 || round == 22 {
            write_stdout("sample\n");
            var ack: u8[>..] = [];
            assert(read_line(ack) && ack[..] == "next");
        }
    }
}

fn main() {
    let fd = completion::descriptor();
    assert(fd >= 0);
    start_pool();
    var raw: u8[>..] = [];
    while raw.len < 270123 { assert(read_stdin(raw,270123-raw.len)); }
    churn(fd,raw);
    stop_pool();
    assert(completion::shutdown() == 0);
}
