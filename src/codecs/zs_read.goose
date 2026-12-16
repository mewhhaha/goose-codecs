// RFC 8878 frame reader. Stage exactly one coded block and release it
// before accepting more input. A checksum can invalidate prior output.
namespace codecs;
import std;
import codecs.stream;
import codecs.decode;
import codecs.zr.blocks;
import codecs.zs.support;

const ZS_MAGIC: i64 = 0;
const ZS_INFO: i64 = 1;
const ZS_HEADER: i64 = 2;
const ZS_BODY: i64 = 3;
const ZS_HASH: i64 = 4;
const ZS_DONE: i64 = 5;
const ZS_WINDOW: i64 = 8388608;

fn cancel(d: zsread::Reader&) {
    if d.error == 0 { d.error = CANCELLED; }
}

fn finish(d: zsread::Reader&) -> i64 {
    if d.error == 0 && (d.phase != ZS_DONE || d.sent < d.plain.len) { d.error = TRUNCATED; }
    return d.error;
}

fn zs_step(d: zsread::Reader&) -> i64 {
    let s = d.stash[..];
    if d.phase == ZS_MAGIC {
        if zsread::little(s[..4]) != 0xfd2fb528 || (s[4]&8) != 0 { return HEADER; }
        if (s[4]&3) != 0 { return DICTIONARY; }
        d.descriptor = s[4] as i64;
        let size_code = d.descriptor>>6;
        let separate = (d.descriptor&32) == 0;
        d.need = if separate && size_code == 0 { 1 } else { (1<<size_code)+(if separate { 1 } else { 0 }) };
        d.phase = ZS_INFO;
    } else if d.phase == ZS_INFO {
        let start = if (d.descriptor&32) == 0 { 1 } else { 0 };
        if s.len > start {
            d.remaining = zsread::little(s[start..]);
            if s.len-start == 2 { d.remaining += 256; }
            if d.remaining < 0 || d.remaining > d.room { return LIMIT; }
        }
        if start == 1 {
            let base = 1024<<((s[0] as i64)>>3);
            d.window = base+(base>>3)*(s[0]&7);
        } else { d.window = d.remaining; }
        if d.window > ZS_WINDOW { return LIMIT; }
        d.limit = min(131072,d.window);
        d.phase = ZS_HEADER;
        d.need = 3;
    } else if d.phase == ZS_HEADER {
        let hdr = zsread::little(s);
        d.last = (hdr&1) != 0;
        d.kind = (hdr>>1)&3;
        d.size = hdr>>3;
        if d.kind == 3 || d.size > d.limit { return CORRUPT; }
        d.phase = ZS_BODY;
        d.need = if d.kind == 1 { 1 } else { d.size };
    } else if d.phase == ZS_BODY {
        d.sent = 0;
        d.plain.clear();
        if d.kind == 0 { d.plain.append(s); }
        else if d.kind == 1 { d.plain.resize(d.size,s[0]); }
        else if !zsread::compressed(d,s) { return CORRUPT; }
        let n = d.plain.len;
        if n > d.room { return LIMIT; }
        d.room -= n;
        if d.remaining >= 0 {
            d.remaining -= n;
            if d.remaining < 0 || (d.last && d.remaining != 0) { return CORRUPT; }
        }
        if (d.descriptor&4) != 0 { codeczs::xxh64_update(d.sum,d.plain); }
        if !d.last {
            zsread::remember(d);
            d.phase = ZS_HEADER;
            d.need = 3;
        } else if (d.descriptor&4) != 0 { d.phase = ZS_HASH; d.need = 4; }
        else { d.phase = ZS_DONE; }
    } else {
        if (codeczs::xxh64_digest(d.sum) as! u32) != zsread::little(s) { return CHECKSUM; }
        d.phase = ZS_DONE;
    }
    return 0;
}

fn decode(d: zsread::Reader&, src: const u8[:], dst: u8[:]) -> i64, i64, i64 {
    if d.room < 0 || d.wire_left < 0 { d.error = INVALID; }
    if d.error == 0 && src.len > d.wire_left { d.error = LIMIT; }
    if d.error < 0 { return 0,0,d.error; }
    var ip: i64 = 0;
    var op: i64 = 0;
    loop {
        let n = min(dst.len-op,d.plain.len-d.sent);
        for i in n { dst[op+i] = d.plain[d.sent+i]; }
        op += n;
        d.sent += n;
        if d.sent < d.plain.len { return ip,op,DRAIN; }
        if d.phase == ZS_DONE {
            if ip == src.len { return ip,op,END; }
            d.error = TRAILING;
            return ip,op,d.error;
        }
        if op == dst.len { return ip,op,DRAIN; }
        let take = min(src.len-ip,d.need-d.stash.len);
        d.stash.append(src[ip..ip+take]);
        d.wire_left -= take;
        ip += take;
        if d.stash.len < d.need { return ip,op,NEED_INPUT; }
        d.error = zs_step(d);
        d.stash.clear();
        if d.error != 0 { return ip,op,d.error; }
    }
}
