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
const ZS_SKIP_SIZE: i64 = 6;
const ZS_SKIP_BODY: i64 = 7;
const ZS_MAX_WINDOW: i64 = 67108864;
const ZS_MAX_FRAMES: i64 = 65536;

// Reuse capacity, never previous frame data. log is the validity marker
// for each entropy table. The next frame cannot reuse a previous table.
fn zs_next(d: zsread::Reader&) {
    d.phase = ZS_MAGIC;
    d.need = 5;
    d.remaining = -1;
    d.history.clear();
    d.head = 0;
    d.recent = [1, 4, 8];
    d.plain_len = 0;
    d.sent = 0;
    d.huff.log = 0;
    d.ll.log = -1;
    d.of.log = -1;
    d.ml.log = -1;
    codeczs::xxh64_reset(d.sum);
}

fn cancel(d: zsread::Reader&) {
    if d.error == 0 { d.error = CANCELLED; }
}

fn finish(d: zsread::Reader&) -> i64 {
    if d.error == 0 && (d.phase != ZS_DONE || d.sent < d.plain_len) { d.error = TRUNCATED; }
    return d.error;
}

fn zs_step(d: zsread::Reader&, s: const u8[:]) -> i64 {
    if d.phase == ZS_MAGIC {
        let magic = zsread::little(s[..4]);
        d.frames += 1;
        if d.max_frames > 1 && (magic & 0xfffffff0) == 0x184d2a50 {
            d.skip = s[4] as i64;
            d.phase = ZS_SKIP_SIZE;
            d.need = 3;
            return 0;
        }
        if magic != 0xfd2fb528 || (s[4] & 8) != 0 { return HEADER; }
        if (s[4] & 3) != 0 { return DICTIONARY; }
        d.descriptor = s[4] as i64;
        let size_code = d.descriptor >> 6;
        let separate = (d.descriptor & 32) == 0;
        d.need = if separate && size_code == 0 { 1 } else { (1 << size_code) + (if separate { 1 } else { 0 }) };
        d.phase = ZS_INFO;
    } else if d.phase == ZS_SKIP_SIZE {
        d.skip += zsread::little(s) << 8;
        if d.skip > d.wire_left { return LIMIT; }
        d.phase = ZS_SKIP_BODY;
    } else if d.phase == ZS_INFO {
        let start = if (d.descriptor & 32) == 0 { 1 } else { 0 };
        if s.len > start {
            d.remaining = zsread::little(s[start..]);
            if s.len - start == 2 { d.remaining += 256; }
            if d.remaining < 0 || d.remaining > d.room { return LIMIT; }
        }
        if start == 1 {
            let base = 1024 << ((s[0] as i64) >> 3);
            d.window = base + (base >> 3) * ((s[0] & 7) as i64);
        } else { d.window = d.remaining; }
        if d.window > d.max_window { return LIMIT; }
        d.limit = min(131072, d.window);
        d.phase = ZS_HEADER;
        d.need = 3;
    } else if d.phase == ZS_HEADER {
        let hdr = zsread::little(s);
        d.last = (hdr & 1) != 0;
        d.kind = (hdr >> 1) & 3;
        d.size = hdr >> 3;
        if d.kind == 3 || d.size > d.limit { return CORRUPT; }
        d.phase = ZS_BODY;
        d.need = if d.kind == 1 { 1 } else { d.size };
    } else if d.phase == ZS_BODY {
        d.sent = 0;
        d.plain_len = 0;
        if d.kind == 0 {
            if s.len > 0 {
                zsread::ensure_plain(d, s.len);
                d.plain[..s.len].move_from(s);
            }
            d.plain_len = s.len;
        } else if d.kind == 1 {
            if d.size > 0 {
                zsread::ensure_plain(d, d.size);
                zsread::fill_rle(d.plain[..d.size], s[0]);
            }
            d.plain_len = d.size;
        } else if !zsread::compressed(d, s) { return CORRUPT; }
        let n = d.plain_len;
        if n > d.room { return LIMIT; }
        d.room -= n;
        if d.remaining >= 0 {
            d.remaining -= n;
            if d.remaining < 0 || (d.last && d.remaining != 0) { return CORRUPT; }
        }
        if (d.descriptor & 4) != 0 { codeczs::xxh64_update(d.sum, d.plain[..n]); }
        if !d.last {
            zsread::remember(d);
            d.phase = ZS_HEADER;
            d.need = 3;
        } else if (d.descriptor & 4) != 0 { d.phase = ZS_HASH; d.need = 4; }
        else { d.phase = ZS_DONE; }
    } else {
        if (codeczs::xxh64_digest(d.sum) as! u32) != (zsread::little(s) as! u32) { return CHECKSUM; }
        d.phase = ZS_DONE;
    }
    return 0;
}

fn decode(d: zsread::Reader&, src: const u8[:], dst: u8[:]) -> i64, i64, i64 {
    if d.error == 0 && (d.room < 0 || d.wire_left < 0 || d.max_frames < 1 ||
        d.max_frames > ZS_MAX_FRAMES || d.max_window < 1 || d.max_window > ZS_MAX_WINDOW) { d.error = INVALID; }
    if d.error == 0 && src.len > d.wire_left { d.error = LIMIT; }
    if d.error < 0 { return 0, 0, d.error; }
    // A blocked consumer also pauses metadata disposal. Do not reset
    // history for a possible next frame until the caller resumes.
    if dst.len == 0 && (d.phase != ZS_DONE || (src.len > 0 && d.frames < d.max_frames)) {
        return 0, 0, DRAIN;
    }
    var ip: i64 = 0;
    var op: i64 = 0;
    loop {
        let n = min(dst.len - op, d.plain_len - d.sent);
        if n != 0 {
            dst[op..op + n].move_from(d.plain[d.sent..d.sent + n]);
            op += n;
            d.sent += n;
        }
        if d.sent < d.plain_len { return ip, op, DRAIN; }
        if d.phase == ZS_SKIP_BODY {
            let skipped = min(src.len - ip, d.skip);
            d.skip -= skipped;
            d.wire_left -= skipped;
            ip += skipped;
            if d.skip > 0 { return ip, op, NEED_INPUT; }
            d.phase = ZS_DONE;
        }
        if d.phase == ZS_DONE {
            if ip == src.len {
                return ip, op, if d.frames == d.max_frames { END } else { NEED_INPUT };
            }
            if d.frames == d.max_frames {
                d.error = if d.max_frames == 1 { TRAILING } else { LIMIT };
                return ip, op, d.error;
            }
            zs_next(d);
        }
        if op == dst.len { return ip, op, DRAIN; }
        // Stream valid RAW blocks chunk-by-chunk directly from src to dst
        // without stashing into d.stash or bouncing through d.plain.
        // Only activate when the full declared block fits within room and
        // declared content size so all error/limit paths stay identical.
        if d.phase == ZS_BODY && d.kind == 0 && d.stash.len == 0
            && d.need <= d.room
            && (d.remaining < 0 || (d.need <= d.remaining && (!d.last || d.need == d.remaining))) {
            let n = min(d.need, min(src.len - ip, dst.len - op));
            if n > 0 {
                let blk = src[ip..ip + n];
                dst[op..op + n].move_from(blk);
                if (d.descriptor & 4) != 0 { codeczs::xxh64_update(d.sum, blk); }
                if !d.last { zsread::remember_slice(d, blk); }
                ip += n;
                op += n;
                d.wire_left -= n;
                d.need -= n;
                d.room -= n;
                if d.remaining >= 0 { d.remaining -= n; }
            }
            if d.need == 0 {
                if !d.last {
                    d.phase = ZS_HEADER;
                    d.need = 3;
                } else if (d.descriptor & 4) != 0 {
                    d.phase = ZS_HASH;
                    d.need = 4;
                } else {
                    d.phase = ZS_DONE;
                }
                continue;
            }
            if ip == src.len { return ip, op, NEED_INPUT; }
            continue;
        }
        // Stream valid RLE blocks directly into dst when the full declared
        // block fits in caller dst, avoiding d.plain bounce copies.
        if d.phase == ZS_BODY && d.kind == 1 && d.stash.len == 0 && ip < src.len
            && d.size <= dst.len - op && d.size <= d.room
            && (d.remaining < 0 || (d.size <= d.remaining && (!d.last || d.size == d.remaining))) {
            let b = src[ip];
            let sz = d.size;
            ip += 1;
            d.wire_left -= 1;
            if sz > 0 {
                let blk = dst[op..op + sz];
                zsread::fill_rle(blk, b);
                if (d.descriptor & 4) != 0 { codeczs::xxh64_update(d.sum, blk); }
                if !d.last { zsread::remember_slice(d, blk); }
                op += sz;
                d.room -= sz;
                if d.remaining >= 0 { d.remaining -= sz; }
            }
            if !d.last {
                d.phase = ZS_HEADER;
                d.need = 3;
            } else if (d.descriptor & 4) != 0 {
                d.phase = ZS_HASH;
                d.need = 4;
            } else {
                d.phase = ZS_DONE;
            }
            continue;
        }
        // Fast zero-stash path when input holds the entire needed header/block.
        if d.stash.len == 0 && src.len - ip >= d.need {
            let need = d.need;
            let blk = src[ip..ip + need];
            ip += need;
            d.wire_left -= need;
            d.error = zs_step(d, blk);
            if d.error != 0 { return ip, op, d.error; }
            continue;
        }
        let take = min(src.len - ip, d.need - d.stash.len);
        d.stash.append(src[ip..ip + take]);
        d.wire_left -= take;
        ip += take;
        if d.stash.len < d.need { return ip, op, NEED_INPUT; }
        d.error = zs_step(d, d.stash[..]);
        d.stash.clear();
        if d.error != 0 { return ip, op, d.error; }
    }
}
