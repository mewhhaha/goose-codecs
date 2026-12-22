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
        else if op > 0 && d.phase != brread::DONE && !(d.phase == brread::PLAIN && d.last) { brread::push_history(d, dst[..op]); }
        return rc;
    }
    loop {
        if d.phase == brread::DONE {
            if ip != src.len || d.bits.bit != d.bits.bytes.len*8 { return ip, op, result(TRAILING); }
            return ip, op, result(END);
        }
        if op == dst.len { return ip, op, result(DRAIN); }
        if d.remaining > d.room && d.phase != brread::SKIP { return ip, op, result(LIMIT); }
        // Fast zero-buffer header decode for byte-aligned PLAIN / empty-last
        // meta-blocks (and initial lgwin=16 + PLAIN), avoiding d.bits.bytes refill.
        if d.bits.bit == d.bits.bytes.len * 8 && ip < src.len {
            if d.phase == brread::META {
                let b0 = src[ip] as i64;
                if (b0 & 3) == 3 && (b0 >> 2) == 0 {
                    ip += 1;
                    d.last = true;
                    d.phase = brread::DONE;
                    continue;
                }
                if src.len - ip >= 3 {
                    let w = b0 | ((src[ip + 1] as i64) << 8) | ((src[ip + 2] as i64) << 16);
                    if (w & 7) == 0 && (w >> 19) == 1 {
                        d.remaining = ((w >> 3) & 0xffff) + 1;
                        d.gi = 0;
                        d.last = false;
                        d.phase = brread::PLAIN;
                        ip += 3;
                        continue;
                    }
                }
            } else if d.phase == brread::WINDOW && src.len - ip >= 3 {
                let w = (src[ip] as i64) | ((src[ip + 1] as i64) << 8) | ((src[ip + 2] as i64) << 16);
                if (w & 15) == 0 && (w >> 20) == 1 {
                    d.window = 65520;
                    d.remaining = ((w >> 4) & 0xffff) + 1;
                    d.gi = 0;
                    d.last = false;
                    d.phase = brread::PLAIN;
                    ip += 3;
                    continue;
                }
            }
        }
        // Fast direct zero-bounce copy for aligned PLAIN blocks: drain any
        // buffered prefix first, then copy straight from src to dst.
        if d.phase == brread::PLAIN && d.remaining > 0 {
            let bpos = d.bits.bit >> 3;
            let bavail = d.bits.bytes.len - bpos;
            if bavail > 0 {
                let n = min(d.remaining, min(dst.len - op, bavail));
                dst[op..op + n].move_from(d.bits.bytes[bpos..bpos + n]);
                d.bits.bit += n * 8;
                op += n;
                d.remaining -= n;
                d.room -= n;
                if d.remaining > 0 && op < dst.len && d.bits.bit == d.bits.bytes.len * 8 && ip < src.len {
                    let m = min(d.remaining, min(dst.len - op, src.len - ip));
                    dst[op..op + m].move_from(src[ip..ip + m]);
                    ip += m;
                    op += m;
                    d.remaining -= m;
                    d.room -= m;
                }
                continue;
            } else if ip < src.len {
                let n = min(d.remaining, min(dst.len - op, src.len - ip));
                dst[op..op + n].move_from(src[ip..ip + n]);
                ip += n;
                op += n;
                d.remaining -= n;
                d.room -= n;
                continue;
            }
        }
        // Fast fused 64-bit-bitbuffer COMMAND/INSERT/DISTANCE/COPY loop.
        if d.remaining > 0 && d.phase >= brread::COMMAND && d.phase <= brread::DISTANCE {
            var avail_buf = d.bits.bytes.len - (d.bits.bit >> 3);
            if avail_buf > 0 && avail_buf < 24 && ip < src.len {
                let n = brread::refill(d.bits, src[ip..], 4096);
                ip += n;
                avail_buf = d.bits.bytes.len - (d.bits.bit >> 3);
            }
            if avail_buf >= 16 {
                let old_bit = d.bits.bit;
                let old_op = op;
                if !brread::decode_fast(d, d.bits.bytes, d.bits.bit, dst, op) {
                    return ip, op, result(CORRUPT);
                }
                if d.bits.bit != old_bit || op != old_op { continue; }
            } else if d.bits.bit == d.bits.bytes.len * 8 && src.len - ip >= 16 {
                var sbit = ip * 8;
                let old_sbit = sbit;
                let old_op = op;
                if !brread::decode_fast(d, src, sbit, dst, op) {
                    return ip, op, result(CORRUPT);
                }
                if sbit != old_sbit || op != old_op {
                    let byte_adv = sbit >> 3;
                    let rem_bits = sbit & 7;
                    if rem_bits == 0 {
                        ip = byte_adv;
                    } else {
                        d.bits.bytes.clear();
                        d.bits.bit = rem_bits;
                        let n = brread::refill(d.bits, src[byte_adv..], 4096);
                        ip = byte_adv + n;
                    }
                    continue;
                }
            }
        }
        let checkpoint = d.bits.bit;
        if !brread::step(d,dst,op) {
            if !d.bits.short { return ip, op, result(CORRUPT); }
            d.bits.bit = checkpoint;
            d.bits.short = false;
            if ip == src.len { return ip, op, result(NEED_INPUT); }
            let cap = if d.phase <= brread::META { 16 } else { 4096 };
            let n = brread::refill(d.bits,src[ip..],cap);
            if n == 0 { return ip, op, result(CORRUPT); }
            ip += n;
        }
    }
}
