namespace codecs;

import std;
import codecs.br.reader;
import codecs.decode;
import codecs.stream;

fn cancel(d: brread::Reader&) {
    if d.error == 0 { d.error = CANCELLED; }
}

fn finish(d: brread::Reader&) -> i64 {
    if d.error == 0 && d.phase != brread::DONE { d.error = TRUNCATED; }
    return d.error;
}

fn decode(d: brread::Reader&, src: const u8[:], dst: u8[:]) -> i64, i64, i64 {
    if d.wire_left < 0 || d.room < 0 { d.error = INVALID; }
    if d.error == 0 && src.len > d.wire_left { d.error = LIMIT; }
    if d.error < 0 { return 0, 0, d.error; }
    var ip: i64 = 0;
    var op: i64 = 0;
    fn result(rc: i64) -> i64 {
        d.wire_left -= ip;
        if rc < 0 { d.error = rc; }
        return rc;
    }
    loop {
        if d.phase == brread::DONE {
            if ip != src.len || d.bits.bit != d.bits.bytes.len*8 { return ip, op, result(TRAILING); }
            return ip, op, result(END);
        }
        if op == dst.len { return ip, op, result(DRAIN); }
        if d.remaining > d.room && d.phase != brread::SKIP { return ip, op, result(LIMIT); }
        let checkpoint = d.bits.bit;
        if !brread::step(d,dst,op) {
            if !d.bits.short { return ip, op, result(CORRUPT); }
            d.bits.bit = checkpoint;
            d.bits.short = false;
            if ip == src.len { return ip, op, result(NEED_INPUT); }
            let n = brread::refill(d.bits,src[ip..]);
            if n == 0 { return ip, op, result(CORRUPT); }
            ip += n;
        }
    }
}
