// Adapted from kaitk/goose-compress under MIT. See THIRD_PARTY.md.
// The zstd frame (RFC 8878): a header declaring the window, blocks, and the
// low 32 bits of the content's XXH64. A block is compressed (§3.1.1.3), with
// its literals as zstd_literals.goose codes them and its sequences coded with
// FSE tables chosen for the block, or raw or RLE where that's no larger.
namespace codeczs;

import std;
import codecs.zs.support;
import codecs.zs.zstd_fse;
import codecs.zs.zstd_literals;

// zstd's levels, 1 to 22, as its own. Each runs the nearest level built so far.
let ZSTD_DEFAULT_LEVEL = 3;
let ZSTD_MAX_LEVEL = 22;
// The largest block this encoder emits (<= RFC 8878 §3.1.1.2.4 128 KiB limit).
let ZSTD_BLOCK_MAX = 1 << 15;
let ZSTD_RAW = 0;
let ZSTD_RLE = 1;
let ZSTD_COMPRESSED = 2;
let ZSTD_TREELESS = 3;
// The window the frame declares (128 KiB, §3.1.1.4) and the active encoder
// history (33 KiB >= 32 KiB cross-block matches), keeping ZstdEncoder compact
// so cold encoder construction avoids zero-filling 286 KiB per stream.
let ZSTD_WINDOW_LOG = 17;
let ZSTD_WINDOW = 1 << ZSTD_WINDOW_LOG;
let ZSTD_HIST = 33792;
let ZSTD_SLIDE = 1024;
let ZSTD_WIN_SIZE = ZSTD_HIST + ZSTD_BLOCK_MAX + ZSTD_SLIDE;
// Compact hash tables that fit in L1/L2 cache and shrink cold init by >3x.
let ZSTD_HASH_LOG = 12;
let ZSTD_HASH_SIZE = 1 << ZSTD_HASH_LOG;
let ZSTD_HASH_BYTES = 4;
let ZSTD_FAST_LOG = 12;
// How fast fast mode steps over input where it finds no match: 1 more position
// a probe for each 2^ZSTD_SKIP_LOG it has gone without one.
let ZSTD_SKIP_LOG = 6;
// Level 3's tables: `head` of the first ZSTD_SHORT_BYTES bytes at a position,
// and `long` of the first 8.
let ZSTD_SHORT_BYTES = 5;
let ZSTD_LONG_LOG = 10;
let ZSTD_LONG_SIZE = 1 << ZSTD_LONG_LOG;
// Level 3's step over input with no match grows by 1 every this many bytes.
let ZSTD_DFAST_STEP = 1 << 7;
// A block ends when it holds this many sequences.
let ZSTD_SEQ_MAX = 1 << 13;

let ZSTD_ZERO_U32: u32[1024] = [0; 1024];
let ZSTD_ZERO_U8: u8[8192] = [0; 8192];

inline fn zstd_grow_u8(v: u8[>..]&, need: i64) {
    while v.len < need {
        let chunk = min(8192, need - v.len);
        v.append(ZSTD_ZERO_U8[..chunk]);
    }
}

// A zstd stream. Its blocks depend only on its input and where it was flushed,
// not on how the input was split across writes: a block is matched once it
// is whole, at ZSTD_BLOCK_MAX bytes or at a flush.
struct ZstdEncoder {
    level: i64 = ZSTD_DEFAULT_LEVEL,
    started: bool = false,
    finished: bool = false,
    check: Xxh64,
    // The offset of win[0], counted from the tables' last clear, which the
    // tables hold modulo 2^32. A stream starts a window past the last one's
    // end, so no entry it finds from before is in reach.
    base: i64 = ZSTD_HIST,
    // win[..fill] holds input; the next block starts at pos.
    fill: i64 = 0,
    pos: i64 = 0,
    // The repeat offsets a decoder holds after the last compressed block
    // (§3.1.1.5), and the two offsets the matcher tries first, its last ones.
    rep0: i64 = 1,
    rep1: i64 = 4,
    rep2: i64 = 8,
    off1: i64 = 1,
    off2: i64 = 4,
    // Each hash bucket's latest offset, 0 for none. An entry only suggests
    // where a match may start, so every candidate is compared. Level 3 uses
    // `long` too. Bounded vectors avoid scalar zero-init loops on construction.
    head: u32[..ZSTD_HASH_SIZE] = [],
    long: u32[..ZSTD_LONG_SIZE] = [],
    nseq: i64 = 0,
    matched: i64 = 0,
    nlit: i64 = 0,
    // The tables a decoder holds for each kind of code, from the last block
    // with sequences, which a block may repeat: kind k's at fse[2k + cur[k]],
    // and the other slot free for the next block's. A frame has none until
    // its first such block.
    tables: bool = false,
    cur: i64[3],
    fse: Fse[..6] = [],
    has_huff: bool = false,
    huff_len: u8[256],
    huff_code: u16[256],
    win: u8[..ZSTD_WIN_SIZE] = [],
}

inline fn zstd_ensure_tables(e: ZstdEncoder&) {
    if e.head.len == 0 {
        for _ in 4 { e.head.append(ZSTD_ZERO_U32); }
    }
    if e.level > 2 && e.long.len == 0 {
        e.long.append(ZSTD_ZERO_U32);
    }
}

fn zstd_encoder(level: i64 = ZSTD_DEFAULT_LEVEL) -> ZstdEncoder {
    assert(level >= 1 && level <= ZSTD_MAX_LEVEL);
    return ZstdEncoder { level: level, check: Xxh64 { .. }, .. };
}

// Starts e over as a new stream, as zstd_encoder(level) would make it. The
// window and the sequences are left as they are: nothing reads them before
// it writes them. The hash tables are kept, with the stream starting out of
// their entries' reach, until its offsets would pass 2^31: the stream then
// codes as a new encoder's does for its first 2 GB, as far as the tables'
// offsets go without wrapping either way.
fn reset(e: ZstdEncoder&, level: i64 = ZSTD_DEFAULT_LEVEL) {
    assert(level >= 1 && level <= ZSTD_MAX_LEVEL);
    e.level = level;
    e.started = false;
    e.finished = false;
    xxh64_reset(e.check);
    e.base += e.fill + ZSTD_HIST;
    if e.base > 1 << 31 {
        e.head.clear();
        e.long.clear();
        e.base = ZSTD_HIST;
    }
    e.win.clear();
    e.fill = 0;
    e.pos = 0;
    e.rep0 = 1;
    e.rep1 = 4;
    e.rep2 = 8;
    e.off1 = 1;
    e.off2 = 4;
    e.nseq = 0;
    e.matched = 0;
    e.tables = false;
    e.has_huff = false;
}

// A full block is held until more input comes, so the last block can carry
// the last-block flag.
fn write(e: ZstdEncoder&, data: const u8[:], out: u8[>..]&) {
    assert(!e.finished);
    zstd_header(e, out);
    xxh64_update(e.check, data);
    var at = 0;
    while at < data.len {
        if e.fill == ZSTD_WIN_SIZE { zstd_slide(e); }
        let take = min(ZSTD_WIN_SIZE - e.fill, data.len - at);
        e.win.append(data[at..at + take]);
        e.fill += take;
        at += take;
        while e.fill - e.pos > ZSTD_BLOCK_MAX {
            next_block(e, out, e.pos + ZSTD_BLOCK_MAX, false);
        }
    }
}

// Ends the output so far on a block, so a reader can decompress all the input
// written so far. zstd blocks end on a byte boundary, so nothing else is
// needed. The stream continues after it.
fn flush(e: ZstdEncoder&, out: u8[>..]&) {
    assert(!e.finished);
    zstd_header(e, out);
    while e.pos < e.fill { next_block(e, out, e.fill, false); }
}

// Ends the stream: the held input, its last block flagged, then the checksum.
// With no input held, the last block is empty.
fn finish(e: ZstdEncoder&, out: u8[>..]&) {
    assert(!e.finished);
    zstd_header(e, out);
    next_block(e, out, e.fill, true);
    while e.pos < e.fill { next_block(e, out, e.fill, true); }
    put_le32(out, xxh64_digest(e.check) as! u32);
    e.finished = true;
}

fn zstd_header(e: ZstdEncoder&, out: u8[>..]&) {
    guard !e.started else { return; }
    e.started = true;
    // The magic number; a descriptor with only the checksum flag, so no
    // content size or dictionary and a window descriptor follows; the window
    // as 2^(10 + exponent).
    out.append([0x28, 0xB5, 0x2F, 0xFD, 0x04, (ZSTD_WINDOW_LOG - 10) << 3]);
}

// Drops the input more than a window before the next block. The window is
// full and holds less than a block past pos, so pos is past the window and
// the slide frees at least ZSTD_SLIDE bytes.
fn zstd_slide(e: ZstdEncoder&) {
    let shift = e.pos - ZSTD_HIST;
    assert(shift >= ZSTD_SLIDE);
    let keep = e.fill - shift;
    e.win[..keep].move_from(e.win[shift..e.fill]);
    e.win.resize(keep);
    e.fill = keep;
    e.pos -= shift;
    e.base += shift;
}

// Writes win[pos..end] as a block, or as much of it as the block's sequences
// reach before they fill. It's flagged as the stream's last if `last` is and
// it reaches end.
fn next_block(e: ZstdEncoder&, out: u8[>..]&, end: i64, last: bool) {
    let start = e.pos;
    let data = e.win[start..end];
    if is_run(data) {
        zstd_stored(out, data, true, last);
        e.pos = end;
        return;
    }
    e.nseq = 0;
    e.matched = 0;
    e.nlit = 0;
    var seqs: u64[>..] = [];
    var lits: u8[>..] = [];
    zstd_ensure_tables(e);
    let stop = if e.level <= 2 { match_zstd_fast(e, seqs, lits, start, end) }
               else { match_zstd_dfast(e, seqs, lits, start, end) };
    zstd_block(e, seqs, lits, out, start, stop, last && stop == end);
    e.pos = stop;
}

// `% ZSTD_HASH_SIZE` lets the compiler drop the table's bounds check.
inline fn hash_zstd32(v: u32) -> i64 {
    return (((v * 0x1e35a7bd) >> (32 - ZSTD_FAST_LOG)) % ZSTD_HASH_SIZE) as! i64;
}

// Fast single-table matcher (levels 1-2): avoids binary::u32le/u64le slice
// pack/unpack overhead via inline byte loads; adaptive skip step accelerates
// past incompressible blocks.
inline fn load32_fast(win: const u8[:], p: i64) -> u32 {
    return (win[p] as u32)
        | ((win[p + 1] as u32) << 8)
        | ((win[p + 2] as u32) << 16)
        | ((win[p + 3] as u32) << 24);
}

fn match_zstd_fast(e: ZstdEncoder&, seqs: u64[>..]&, lits: u8[>..]&, start: i64, end: i64) -> i64 {
    let head = e.head[..ZSTD_HASH_SIZE];
    let win = e.win[..end];
    assert(head.len == ZSTD_HASH_SIZE);
    let limit = end - 8;
    var anchor = start;
    var ip = start;
    var off1 = e.off1;
    var off2 = e.off2;
    let base = e.base;
    while ip + 1 < limit {
        let here = (base + ip) as! u32;
        let b0 = win[ip] as u32;
        let b1 = win[ip + 1] as u32;
        let b2 = win[ip + 2] as u32;
        let b3 = win[ip + 3] as u32;
        let v0 = b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
        let h0 = hash_zstd32(v0);
        let c0 = head[h0];
        head[h0] = here;
        var p = ip + 2;
        var d = off1;
        let b4 = win[ip + 4] as u32;
        if d <= p && win[p - d] == (b2 as! u8) && win[p + 1 - d] == (b3 as! u8)
            && win[p + 2 - d] == (b4 as! u8) && win[p + 3 - d] == win[ip + 5] {
            if p - 1 - d >= 0 && win[p - 1] == win[p - 1 - d] { p--; }
        } else {
            p = ip;
            d = (here - c0) as i64;
            if !(d >= 1 && d < ZSTD_HIST && d <= p
                && win[p - d] == (b0 as! u8) && win[p + 1 - d] == (b1 as! u8)
                && win[p + 2 - d] == (b2 as! u8) && win[p + 3 - d] == (b3 as! u8)) {
                let v1 = b1 | (b2 << 8) | (b3 << 16) | (b4 << 24);
                let h1 = hash_zstd32(v1);
                let c1 = head[h1];
                head[h1] = here + 1;
                p = ip + 1;
                d = ((here + 1) - c1) as i64;
                if !(d >= 1 && d < ZSTD_HIST && d <= p
                    && win[p - d] == (b1 as! u8) && win[p + 1 - d] == (b2 as! u8)
                    && win[p + 2 - d] == (b3 as! u8) && win[p + 3 - d] == (b4 as! u8)) {
                    let gap = ip - anchor;
                    ip += (gap >> ZSTD_SKIP_LOG) + 2;
                    if e.nseq == 0 && gap >= 512 { ip += gap >> 4; }
                    continue;
                }
            }
            while p > anchor && p - d > 0 && win[p - 1] == win[p - 1 - d] { p--; }
            off2 = off1;
            off1 = d;
        }
        let len = 4 + zstd_match_len(win, p - d + 4, p + 4, end - p - 4);
        zstd_seq(e, seqs, lits, anchor, p - anchor, d, len);
        ip = p + len;
        anchor = ip;
        guard e.nseq < ZSTD_SEQ_MAX else { break; }
        guard ip <= limit else { continue; }
        head[hash_zstd32(load32_fast(win, ip - 2))] = (base + ip - 2) as! u32;
        while ip <= limit && off2 <= ip && win[ip - off2] == win[ip]
            && load32_fast(win, ip - off2) == load32_fast(win, ip) {
            let n = 4 + zstd_match_len(win, ip - off2 + 4, ip + 4, end - ip - 4);
            let t = off2;
            off2 = off1;
            off1 = t;
            head[hash_zstd32(load32_fast(win, ip))] = (base + ip) as! u32;
            zstd_seq(e, seqs, lits, ip, 0, off1, n);
            ip += n;
            anchor = ip;
            guard e.nseq < ZSTD_SEQ_MAX else { break; }
        }
        guard e.nseq < ZSTD_SEQ_MAX else { break; }
    }
    e.off1 = off1;
    e.off2 = off2;
    return if e.nseq == ZSTD_SEQ_MAX { anchor } else { end };
}

inline fn hash_short(v: u64) -> i64 {
    return ((((v << (64 - 8 * ZSTD_SHORT_BYTES)) * 0x9E3779B97F4A7C15) >> (64 - ZSTD_HASH_LOG))
        % ZSTD_HASH_SIZE) as! i64;
}

inline fn hash_long(v: u64) -> i64 {
    return (((v * 0x9E3779B97F4A7C15) >> (64 - ZSTD_LONG_LOG)) % ZSTD_LONG_SIZE) as! i64;
}

// Level 3, after libzstd's ZSTD_dfast: each position checks the last offset
// one position on, then the long table, then the short one, where a match
// takes the next position's long match if that's longer. A match is extended
// backward, then forward to the block's end; after it, the offset before the
// last is tried at once, as at level 1. The step grows by one position every
// ZSTD_DFAST_STEP without a match. Returns where the block ends, as
// match_zstd_fast does.
fn match_zstd_dfast(e: ZstdEncoder&, seqs: u64[>..]&, lits: u8[>..]&, start: i64, end: i64) -> i64 {
    // A position is probed only with 8 bytes after it, which the hashes read.
    let limit = end - 8;
    var anchor = start;
    var ip = start;
    var off1 = e.off1;
    var off2 = e.off2;
    while ip + 1 <= limit {
        var step = 1;
        var next_step = ip + ZSTD_DFAST_STEP;
        var ip1 = ip + 1;
        // One little-endian probe supplies both hashes, the prefix,
        // and the four-byte repeat check one byte ahead.
        var current = load64(e.win, ip);
        var hl0 = hash_long(current);
        var cl0 = e.long[hl0];
        var hl1 = 0;
        // The match: where it starts, its distance, and its length, with p
        // left at -1 if the search reaches the block's end first.
        var p = -1;
        var d = 0;
        var len = 0;
        var rep = false;
        while ip1 <= limit {
            let here = (e.base + ip) as! u32;
            let hs0 = hash_short(current);
            let cs0 = e.head[hs0];
            e.long[hl0] = here;
            e.head[hs0] = here;
            if off1 <= ip + 1 && load32(e.win, ip + 1 - off1) == ((current >> 8) as! u32) {
                p = ip + 1;
                d = off1;
                len = 4 + zstd_match_len(e.win,p - d + 4, p + 4, end - p - 4);
                rep = true;
                break;
            }
            let following = load64(e.win, ip1);
            hl1 = hash_long(following);
            let dl = (here - cl0) as i64;
            if dl >= 1 && dl < ZSTD_HIST && dl <= ip && load64(e.win, ip - dl) == current {
                p = ip;
                d = dl;
                len = 8 + zstd_match_len(e.win,p - d + 8, p + 8, end - p - 8);
                break;
            }
            let cl1 = e.long[hl1];
            let ds = (here - cs0) as i64;
            if ds >= 1 && ds < ZSTD_HIST && ds <= ip && load32(e.win, ip - ds) == (current as! u32) {
                p = ip;
                d = ds;
                len = 4 + zstd_match_len(e.win,p - d + 4, p + 4, end - p - 4);
                let d1 = ((e.base + ip1) as! u32 - cl1) as i64;
                if d1 >= 1 && d1 < ZSTD_HIST && d1 <= ip1 &&
                   load64(e.win, ip1 - d1) == following {
                    let n = 8 + zstd_match_len(e.win,ip1 - d1 + 8, ip1 + 8, end - ip1 - 8);
                    if n > len {
                        p = ip1;
                        d = d1;
                        len = n;
                    }
                }
                break;
            }
            if ip1 >= next_step {
                step++;
                next_step += ZSTD_DFAST_STEP;
            }
            ip = ip1;
            ip1 += step;
            current = following;
            hl0 = hl1;
            cl0 = cl1;
        }
        guard p >= 0 else { break; }
        let probe = ip;
        if !rep {
            while p > anchor && p - d > 0 && e.win[p - 1] == e.win[p - 1 - d] {
                p--;
                len++;
            }
            off2 = off1;
            off1 = d;
            // ip1 is inside the match only while the step is under the
            // shortest match.
            if step < 4 { e.long[hl1] = (e.base + ip1) as! u32; }
        }
        zstd_seq(e, seqs, lits, anchor, p - anchor, d, len);
        ip = p + len;
        anchor = ip;
        guard e.nseq < ZSTD_SEQ_MAX else { break; }
        guard ip <= limit else { continue; }
        let v2 = load64(e.win, probe + 2);
        e.long[hash_long(v2)] = (e.base + probe + 2) as! u32;
        e.head[hash_short(v2)] = (e.base + probe + 2) as! u32;
        e.long[hash_long(load64(e.win, ip - 2))] = (e.base + ip - 2) as! u32;
        e.head[hash_short(load64(e.win, ip - 1))] = (e.base + ip - 1) as! u32;
        while ip <= limit && off2 <= ip && load32(e.win, ip - off2) == load32(e.win, ip) {
            let n = 4 + zstd_match_len(e.win,ip - off2 + 4, ip + 4, end - ip - 4);
            let t = off2;
            off2 = off1;
            off1 = t;
            let v = load64(e.win, ip);
            e.long[hash_long(v)] = (e.base + ip) as! u32;
            e.head[hash_short(v)] = (e.base + ip) as! u32;
            zstd_seq(e, seqs, lits, ip, 0, off1, n);
            ip += n;
            anchor = ip;
            guard e.nseq < ZSTD_SEQ_MAX else { break; }
        }
        guard e.nseq < ZSTD_SEQ_MAX else { break; }
    }
    e.off1 = off1;
    e.off2 = off2;
    return if e.nseq == ZSTD_SEQ_MAX { anchor } else { end };
}

inline fn zstd_match_len(win: const u8[:], a: i64, b: i64, most: i64) -> i64 {
    var n: i64 = 0;
    if most >= 8 {
        let d0 = load64(win, a) ^ load64(win, b);
        if d0 != 0 { return (ctz(d0) >> 3) as i64; }
        n = 8;
        if most >= 16 {
            let d1 = load64(win, a + 8) ^ load64(win, b + 8);
            if d1 != 0 { return 8 + ((ctz(d1) >> 3) as i64); }
            n = 16;
            var step: i64 = 16;
            while n + step <= most && win[a + n..a + n + step] == win[b + n..b + n + step] {
                n += step;
                if step < 1024 { step <<= 1; }
            }
            while step >= 16 {
                if n + step <= most && win[a + n..a + n + step] == win[b + n..b + n + step] { n += step; }
                step >>= 1;
            }
            if n + 8 <= most {
                let d2 = load64(win, a + n) ^ load64(win, b + n);
                if d2 != 0 { return n + ((ctz(d2) >> 3) as i64); }
                n += 8;
            }
        }
    }
    while n < most && win[a + n] == win[b + n] { n += 1; }
    return n;
}

// Stores a sequence: the literals win[from..from + lits], then a match.
inline fn zstd_seq(e: ZstdEncoder&, seqs: u64[>..]&, lits_buf: u8[>..]&, from: i64, lits: i64, dist: i64, len: i64) {
    if lits > 0 { lits_buf.append(e.win[from..from + lits]); }
    e.nlit += lits;
    seqs.push(lits as! u64 | (len as! u64) << 20 | (dist as! u64) << 40);
    e.nseq++;
    e.matched += len;
}

// One block of win[start..end]: compressed where that's smaller, else raw, or
// RLE where it's one repeated byte.
fn zstd_block(e: ZstdEncoder&, seqs: u64[>..]&, lits_buf: u8[>..]&, out: u8[>..]&, start: i64, end: i64, last: bool) {
    let data = e.win[start..end];
    let run = false;
    if !run {
        let n = e.nseq;
        // Fast path for zero-sequence (incompressible or literal-only) blocks:
        // avoid copying into lits_buf and avoid zeroing sequence histogram/table arrays.
        if n == 0 {
            if data.len >= 4096 {
                var probe: u16[256] = [0; 256];
                var most: u16 = 0;
                for q in 1024 {
                    let b = data[q] as i64;
                    let c = probe[b] + 1;
                    probe[b] = c;
                    if c > most { most = c; }
                }
                if most <= 12 {
                    zstd_stored(out, data, false, last);
                    return;
                }
            }
            var l = ZstdLits { .. };
            plan_literals(data, l, e.has_huff, e.huff_len, e.huff_code, e.level <= 2);
            if l.size + 1 < data.len {
                let at = out.len;
                put_le24(out, 0);
                put_literals(out, data, l);
                out.push(0);
                let h = (out.len - at - 3) << 3 | ZSTD_COMPRESSED << 1 | (if last { 1 } else { 0 });
                out[at] = h as! u8;
                out[at + 1] = (h >> 8) as! u8;
                out[at + 2] = (h >> 16) as! u8;
                if l.kind == ZSTD_COMPRESSED {
                    e.has_huff = true;
                    e.huff_len = l.len;
                    e.huff_code = l.code;
                }
                return;
            }
            zstd_stored(out, data, false, last);
            return;
        }
        if e.fse.len == 0 {
            for _ in 6 { e.fse.push(Fse { .. }); }
        }
        // The literals after the last match.
        let nl = data.len - e.matched;
        let tail = nl - e.nlit;
        if tail > 0 { lits_buf.append(data[data.len - tail..]); }
        let lits = lits_buf[..nl];
        var l = ZstdLits { .. };
        plan_literals(lits, l, e.has_huff, e.huff_len, e.huff_code, e.level <= 2);
        var cl: i64[64] = [0; 64];
        var co: i64[64] = [0; 64];
        var cm: i64[64] = [0; 64];
        var llc: u8[>..] = [];
        var ofc: u8[>..] = [];
        var mlc: u8[>..] = [];
        let r0, r1, r2 = code_seqs(e, seqs, llc, ofc, mlc, cl, co, cm);
        let sh = if n < 128 { 2 } else if n < 0x7F00 { 3 } else { 4 };
        var size = l.size + sh;
        var bound = size;
        // Each kind's mode and description, and the slot of its table.
        var mode: i64[3] = [0; 3];
        var slot: i64[3] = [0; 3];
        var desc: Bits[3] = [Bits { .. }; 3];
        let first = [llc[n - 1], ofc[n - 1], mlc[n - 1]];
        var bits = 1;
        for k in 3 {
            let kc = if k == ZSTD_LL { cl[..FSE_SYMS] } else if k == ZSTD_OF { co[..FSE_SYMS] }
                     else { cm[..FSE_SYMS] };
            mode[k] = plan_table(e, k, kc, first[k], desc[k]);
            slot[k] = 2 * k + (if mode[k] == FSE_REPEAT { e.cur[k] } else { 1 - e.cur[k] });
            size += desc[k].o;
            bits += seq_bound(e.fse[slot[k]], k, kc);
        }
        bound = size + (bits + 7) / 8;
        if bound >= data.len {
            let tl .= e.fse[slot[ZSTD_LL]];
            let to .= e.fse[slot[ZSTD_OF]];
            let tm .= e.fse[slot[ZSTD_ML]];
            size += (seq_bits(n, llc, ofc, mlc, tl, to, tm) + 1 + 7) / 8;
        }
        if bound < data.len || size < data.len {
            let at = out.len;
            put_le24(out, 0);
            put_literals(out, lits, l);
            if n < 128 {
                out.push(n as! u8);
            } else if n < 0x7F00 {
                out.append([(n >> 8 | 0x80) as! u8, n as! u8]);
            } else {
                out.append([0xFF, (n - 0x7F00) as! u8, ((n - 0x7F00) >> 8) as! u8]);
            }
            out.push((mode[ZSTD_LL] << 6 | mode[ZSTD_OF] << 4 | mode[ZSTD_ML] << 2) as! u8);
            for k in 3 {
                out.append(desc[k].buf[..desc[k].o]);
                e.cur[k] = slot[k] - 2 * k;
            }
            e.tables = true;
            put_seqs(n, seqs, llc, ofc, mlc, out, e.fse[slot[ZSTD_LL]], e.fse[slot[ZSTD_OF]],
                     e.fse[slot[ZSTD_ML]]);
            let h = (out.len - at - 3) << 3 | ZSTD_COMPRESSED << 1 | (if last { 1 } else { 0 });
            out[at] = h as! u8;
            out[at + 1] = (h >> 8) as! u8;
            out[at + 2] = (h >> 16) as! u8;
            if l.kind == ZSTD_COMPRESSED {
                e.has_huff = true;
                e.huff_len = l.len;
                e.huff_code = l.code;
            }
            e.rep0 = r0;
            e.rep1 = r1;
            e.rep2 = r2;
            return;
        }
    }
    zstd_stored(out, data, run, last);
}

// The most bits kind k's codes, of these counts, take in table t: each code's
// extra bits, and the most bits a state of its writes. The first sequence's
// state, written whole, is at most t.log of them.
fn seq_bound(t: Fse&, k: i64, count: const i64[:]) -> i64 {
    let most = (2 << t.log) - 1;
    var bits = t.log;
    for c, s in count {
        guard c > 0 else { continue; }
        let extra = if k == ZSTD_LL { LL_BITS[s] } else if k == ZSTD_ML { ML_BITS[s] } else { s };
        bits += c * (((most + t.dnb[s]) >> 16) + extra);
    }
    return bits;
}

inline fn is_run(data: const u8[:]) -> bool {
    let n = data.len;
    if n <= 1 || data[0] != data[1] || data[0] != data[n - 1] { return false; }
    return data[..n - 1] == data[1..];
}

fn code_seqs(e: ZstdEncoder&, seqs_v: u64[>..]&, llc_v: u8[>..]&, ofc_v: u8[>..]&, mlc_v: u8[>..]&, cl: i64[64]&, co: i64[64]&, cm: i64[64]&) -> i64, i64, i64 {
    let n = e.nseq;
    zstd_grow_u8(llc_v, n);
    zstd_grow_u8(ofc_v, n);
    zstd_grow_u8(mlc_v, n);
    let seqs = seqs_v[..n];
    let llc = llc_v[..n];
    let ofc = ofc_v[..n];
    let mlc = mlc_v[..n];
    var r0 = e.rep0;
    var r1 = e.rep1;
    var r2 = e.rep2;
    for i in n {
        let s = seqs[i];
        let lits = s & 0xFFFFF;
        let d = (s >> 40) as i64;
        var v = d + 3;
        if lits > 0 && d == r0 {
            v = 1;
        } else if d == r1 {
            v = if lits > 0 { 2 } else { 1 };
            r1 = r0;
            r0 = d;
        } else if d == r2 {
            v = if lits > 0 { 3 } else { 2 };
            r2 = r1;
            r1 = r0;
            r0 = d;
        } else {
            if lits == 0 && d == r0 - 1 { v = 3; }
            r2 = r1;
            r1 = r0;
            r0 = d;
        }
        seqs[i] = (s & 0xFFFFFFFFFF) | (v as! u64) << 40;
        let lc = ll_code(lits as i64) as! u8;
        let oc = offset_code(v) as! u8;
        let mc = ml_code(((s >> 20) & 0xFFFFF) as i64 - 3) as! u8;
        llc[i] = lc;
        ofc[i] = oc;
        mlc[i] = mc;
        cl[lc & 63]++;
        co[oc & 63]++;
        cm[mc & 63]++;
    }
    return r0, r1, r2;
}

// The kinds of a sequence's codes, in the order a block gives their modes
// (§3.1.1.3.2.1): literal lengths, offsets, and match lengths. Each has a
// predefined table, and a built one takes an accuracy of at most SEQ_LOG.
let ZSTD_LL = 0;
let ZSTD_OF = 1;
let ZSTD_ML = 2;
let SEQ_LOG = [9, 8, 9];

// The modes a block codes each kind in (§3.1.1.3.2.1.1).
let FSE_PREDEFINED = 0;
let FSE_RLE = 1;
let FSE_COMPRESSED = 2;
let FSE_REPEAT = 3;

// Chooses the table of kind k for the block's codes, of these counts, the
// last sequence's being `first`: the predefined one, the last block's again,
// an RLE table where there's one code, or one built from the counts,
// whichever fse_cost says takes the fewest bits, its description included.
// Builds it in the kind's free slot unless it's repeated, writes its
// description to desc, and returns its mode.
fn plan_table(e: ZstdEncoder&, k: i64, count: const i64[:], first: i64, desc: Bits&) -> i64 {
    let pre .= ZSTD_PREDEF[k];
    var mode = FSE_PREDEFINED;
    var best = fse_cost(pre.norm[..pre.nsym], pre.log, count, first);
    // The predefined table codes offsets below 2^29, past any window here.
    assert(best >= 0);
    if e.tables {
        let t .= e.fse[2 * k + e.cur[k]];
        let c = fse_cost(t.norm[..t.nsym], t.log, count, first);
        if c >= 0 && c < best {
            // Reusing the previous block's tuned FSE table costs 0 header bytes;
            // skip expensive fse_normalize + fse_build on subsequent blocks.
            if e.level <= 2 { return FSE_REPEAT; }
            mode = FSE_REPEAT;
            best = c;
        }
    }
    var top = 0;
    var kinds = 0;
    var total = 0;
    for c, s in count {
        if c > 0 {
            top = s;
            kinds++;
            total += c;
        }
    }
    var norm: i64[FSE_SYMS] = [0; FSE_SYMS];
    var log = 0;
    if kinds == 1 {
        if 8 << 8 < best {
            mode = FSE_RLE;
            norm[top] = 1;
        }
    } else if e.level > 2 || total >= 64 {
        // libzstd's FSE_optimalTableLog: fewer states for fewer codes, but
        // enough for each code to take one.
        let least = min(log2(total) + 1, log2(top) + 2);
        log = max(max(min(SEQ_LOG[k], log2(total - 1) - 2), least), 5);
        // Large blocks, as libzstd's ZSTD_useLowProbCount.
        fse_normalize(count[..top + 1], total, log, norm[..top + 1], total >= 2048);
        var b = Bits { .. };
        put_fse_header(b, norm[..top + 1], log);
        let c = (b.o << 11) + fse_cost(norm[..top + 1], log, count, first);
        if c < best {
            mode = FSE_COMPRESSED;
            desc = b;
        }
    }
    guard mode != FSE_REPEAT else { return mode; }
    let t .= e.fse[2 * k + 1 - e.cur[k]];
    if mode == FSE_PREDEFINED {
        t = pre;
    } else {
        fse_build(t, norm[..top + 1], log);
        if mode == FSE_RLE { bits_put(desc, top, 8); }
    }
    return mode;
}

// Literal lengths and match lengths as codes with extra bits (§3.1.1.3.2.1.1):
// each code's baseline and extra bits' count.
let LL_BASE = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 18, 20, 22, 24,
               28, 32, 40, 48, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384, 32768,
               65536];
let LL_BITS = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 3, 3, 4,
               6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16];
let ML_BASE = [3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23,
               24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 37, 39, 41, 43, 47, 51, 59,
               67, 83, 99, 131, 259, 515, 1027, 2051, 4099, 8195, 16387, 32771, 65539];
let ML_BITS = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
               0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11, 12,
               13, 14, 15, 16];
// The codes of the short lengths, from the tables above; longer ones take a
// code a power of two.
let LL_CODE = length_codes(LL_BASE, 0, 64);
let ML_CODE = length_codes(ML_BASE, 3, 128);

fn length_codes(base: const i64[:], min: i64, n: i64) -> u8[128] {
    var t: u8[128] = [0; 128];
    var c = 0;
    for i in n {
        while c + 1 < base.len && base[c + 1] <= min + i { c++; }
        t[i] = c as! u8;
    }
    return t;
}

inline fn ll_code(lits: i64) -> i64 {
    return if lits < 64 { LL_CODE[lits] } else { log2_zstd(lits) + 19 };
}

// The code of a match length less 3.
inline fn ml_code(x: i64) -> i64 {
    return if x < 128 { ML_CODE[x] } else { log2_zstd(x) + 36 };
}

// The base-2 logarithm, rounded down, of x below 2^24.
inline fn log2_zstd(x: i64) -> i64 {
    return if x >= 1 << 16 { 16 + LOG2[(x >> 16) & 255] }
           else if x >= 256 { 8 + LOG2[(x >> 8) & 255] }
           else { LOG2[x & 255] };
}

inline fn offset_code(v: i64) -> i64 {
    let lo = LOG2[v & 255];
    let hi = 8 + LOG2_HI[(v >> 8) & 1023];
    return if v >= 256 { hi } else { lo };
}

let LOG2_HI = log2_hi_tab();

fn log2_hi_tab() -> u8[1024] {
    var t: u8[1024] = [0; 1024];
    for i in 2..1024 { t[i] = t[i >> 1] + 1; }
    return t;
}

// The predefined distributions (§3.1.1.3.2.2), where -1 is a probability
// "less than 1".
let LL_NORM = [4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, 2,
               3, 2, 1, 1, 1, 1, 1, -1, -1, -1, -1];
let ML_NORM = [1, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
               1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1,
               -1, -1, -1, -1];
let OF_NORM = [1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1,
               -1, -1, -1, -1];
let ZSTD_PREDEF = [fse_table(LL_NORM, 6), fse_table(OF_NORM, 5), fse_table(ML_NORM, 6)];

// Codes symbol s before state v of t: the bits it writes, v's low ones, and
// the state it moves to.
inline fn fse_step(t: Fse&, v: i64, s: i64) -> i64, i64 {
    let n = (v + t.dnb[s]) >> 16;
    return n, t.next[(v >> n) + t.dfs[s]];
}

// The bits put_seqs writes with tables tl, to, and tm, the closing 1 bit
// aside.
fn seq_bits(nseq: i64, llc: const u8[:], ofc: const u8[:], mlc: const u8[:], tl: Fse&, to: Fse&, tm: Fse&) -> i64 {
    var i = nseq - 1;
    var sl = fse_first(tl, llc[i]);
    var so = fse_first(to, ofc[i]);
    var sm = fse_first(tm, mlc[i]);
    var n = tl.log + to.log + tm.log;
    loop {
        n += LL_BITS[llc[i]] + ML_BITS[mlc[i]] + ofc[i];
        guard i > 0 else { break; }
        i--;
        let no, vo = fse_step(to, so, ofc[i]);
        let nm, vm = fse_step(tm, sm, mlc[i]);
        let nl, vl = fse_step(tl, sl, llc[i]);
        n += no + nm + nl;
        so = vo;
        sm = vm;
        sl = vl;
    }
    return n;
}

// The sequences' bitstream (§3.1.1.3.2.1.2), which a decoder reads from its
// end: so it's written from the last sequence to the first. Each sequence
// writes the states its decoder moves on by, offset's first, then its extra
// bits, the literal length's first, and the first sequence's states close it,
// the literal length's last, then a 1 bit. A sequence's bits go to a buffer
// at once, and the whole bytes are kept: the states take at most 26 bits and
// fewer than 8 are left over, so up to 30 extra bits fit a u64. With more,
// the states and the literal length's extra bits go first.
fn put_seqs(nseq: i64, seqs: const u64[:], llc: const u8[:], ofc: const u8[:], mlc: const u8[:], out: u8[>..]&, tl: Fse&, to: Fse&, tm: Fse&) {
    // A sequence writes up to 12 bytes before the buffer is checked.
    var buf: u8[STAGE + 32] = [0; STAGE + 32];
    var o = 0;
    var i = nseq - 1;
    var sl = fse_first(tl, llc[i]);
    var so = fse_first(to, ofc[i]);
    var sm = fse_first(tm, mlc[i]);
    // Compute extra bits directly here (not via a multi-return `inline fn`)
    // so `goosew -O2` thread-spawn global analysis always retains `ML_BASE`.
    let s0 = seqs[i];
    let lc0 = llc[i] as i64;
    let mc0 = mlc[i] as i64;
    let oc0 = ofc[i] as i64;
    let lx = (s0 & 0xFFFFF) - LL_BASE[lc0] as! u64;
    let ln = LL_BITS[lc0];
    let mx = ((s0 >> 20) & 0xFFFFF) - ML_BASE[mc0] as! u64;
    let mn = ML_BITS[mc0];
    let ox = (s0 >> 40) - (1 << oc0) as! u64;
    let on = oc0;
    var bits = lx | mx << ln | ox << (ln + mn);
    var nbits = ln + mn + on;
    if nbits >= 32 {
        buf[o] = bits as! u8;
        buf[o + 1] = (bits >> 8) as! u8;
        buf[o + 2] = (bits >> 16) as! u8;
        buf[o + 3] = (bits >> 24) as! u8;
        o += 4;
        bits >>= 32;
        nbits -= 32;
    }
    while i > 0 {
        i--;
        let no, vo = fse_step(to, so, ofc[i]);
        bits |= ((so & ((1 << no) - 1)) as! u64) << nbits;
        nbits += no;
        so = vo;
        let nm, vm = fse_step(tm, sm, mlc[i]);
        bits |= ((sm & ((1 << nm) - 1)) as! u64) << nbits;
        nbits += nm;
        sm = vm;
        let nl, vl = fse_step(tl, sl, llc[i]);
        bits |= ((sl & ((1 << nl) - 1)) as! u64) << nbits;
        nbits += nl;
        sl = vl;
        if nbits >= 32 {
            buf[o] = bits as! u8;
            buf[o + 1] = (bits >> 8) as! u8;
            buf[o + 2] = (bits >> 16) as! u8;
            buf[o + 3] = (bits >> 24) as! u8;
            o += 4;
            bits >>= 32;
            nbits -= 32;
        }
        let s1 = seqs[i];
        let lc1 = llc[i] as i64;
        let mc1 = mlc[i] as i64;
        let oc1 = ofc[i] as i64;
        let lx1 = (s1 & 0xFFFFF) - LL_BASE[lc1] as! u64;
        let ln1 = LL_BITS[lc1];
        let mx1 = ((s1 >> 20) & 0xFFFFF) - ML_BASE[mc1] as! u64;
        let mn1 = ML_BITS[mc1];
        let ox1 = (s1 >> 40) - (1 << oc1) as! u64;
        let on1 = oc1;
        let tot1 = ln1 + mn1 + on1;
        if nbits + tot1 < 64 {
            bits |= (lx1 | (mx1 << ln1) | (ox1 << (ln1 + mn1))) << nbits;
            nbits += tot1;
            if nbits >= 32 {
                buf[o] = bits as! u8;
                buf[o + 1] = (bits >> 8) as! u8;
                buf[o + 2] = (bits >> 16) as! u8;
                buf[o + 3] = (bits >> 24) as! u8;
                o += 4;
                bits >>= 32;
                nbits -= 32;
            }
        } else {
            bits |= lx1 << nbits;
            nbits += ln1;
            if nbits >= 32 {
                buf[o] = bits as! u8;
                buf[o + 1] = (bits >> 8) as! u8;
                buf[o + 2] = (bits >> 16) as! u8;
                buf[o + 3] = (bits >> 24) as! u8;
                o += 4;
                bits >>= 32;
                nbits -= 32;
            }
            bits |= mx1 << nbits;
            nbits += mn1;
            if nbits >= 32 {
                buf[o] = bits as! u8;
                buf[o + 1] = (bits >> 8) as! u8;
                buf[o + 2] = (bits >> 16) as! u8;
                buf[o + 3] = (bits >> 24) as! u8;
                o += 4;
                bits >>= 32;
                nbits -= 32;
            }
            bits |= ox1 << nbits;
            nbits += on1;
            if nbits >= 32 {
                buf[o] = bits as! u8;
                buf[o + 1] = (bits >> 8) as! u8;
                buf[o + 2] = (bits >> 16) as! u8;
                buf[o + 3] = (bits >> 24) as! u8;
                o += 4;
                bits >>= 32;
                nbits -= 32;
            }
        }
        if o >= STAGE {
            out.append(buf[..o]);
            o = 0;
        }
    }
    bits |= ((sm & ((1 << tm.log) - 1)) as! u64) << nbits;
    nbits += tm.log;
    bits |= ((so & ((1 << to.log) - 1)) as! u64) << nbits;
    nbits += to.log;
    bits |= ((sl & ((1 << tl.log) - 1)) as! u64) << nbits;
    nbits += tl.log;
    bits |= (1 as u64) << nbits;
    nbits++;
    while nbits >= 8 {
        buf[o] = bits as! u8;
        o += 1;
        bits >>= 8;
        nbits -= 8;
    }
    if nbits > 0 {
        buf[o] = bits as! u8;
        o += 1;
    }
    out.append(buf[..o]);
}

// A block of data, not compressed: one repeated byte as an RLE block, the
// rest raw.
fn zstd_stored(out: u8[>..]&, data: const u8[:], run: bool, last: bool) {
    assert(data.len <= ZSTD_BLOCK_MAX);
    let kind = if run { ZSTD_RLE } else { ZSTD_RAW };
    put_le24(out, data.len << 3 | kind << 1 | (if last { 1 } else { 0 }));
    if kind == ZSTD_RLE {
        out.push(data[0]);
    } else {
        out.append(data);
    }
}

inline fn put_le24(out: u8[>..]&, v: i64) {
    out.append([v as! u8, (v >> 8) as! u8, (v >> 16) as! u8]);
}
