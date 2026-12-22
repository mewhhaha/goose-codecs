// RFC 8878 sections 3.1.1.3 and 3.1.1.4.
namespace zsread;
import std;
import codecs.zr.entropy;
import codecs.zs.zstd;

root struct Reader {
    wire_left: i64,
    sent: i64 = 0,
    room: i64,
    // Wire and plaintext budgets cover the whole sequence.
    max_window: i64 = 8388608,
    max_frames: i64 = 1,
    frames: i64 = 0,
    skip: i64 = 0,
    phase: i64 = 0,
    error: i64 = 0,
    need: i64 = 5,
    stash: u8[>..] = [],
    descriptor: i64 = 0,
    remaining: i64 = -1,
    last: bool = false,
    kind: i64 = 0,
    size: i64 = 0,
    sum: codeczs::Xxh64 = codeczs::Xxh64 { .. },

    limit: i64 = 0,
    window: i64 = 0,
    history: u8[>..] = [],
    head: i64 = 0,
    recent: i64[3] = [1,4,8],
    plain: u8[>..] = [],
    plain_len: i64 = 0,
    lit: u8[>..] = [],
    lit_len: i64 = 0,
    huff: Huffman = Huffman {},
    ll: Fse = Fse {},
    of: Fse = Fse {},
    ml: Fse = Fse {},
}

let ZR_ZERO_U8: u8[32768] = [0; 32768];
let ZR_RLE_PERIOD: u8[16] = [0, 16, 16, 18, 16, 20, 18, 21, 16, 18, 20, 22, 24, 26, 28, 30];

inline fn grow_zero_u8(v: u8[>..]&, need: i64) {
    while v.len < need {
        let chunk = min(32768, need - v.len);
        v.append(ZR_ZERO_U8[..chunk]);
    }
}

inline fn ensure_plain_buf(plain: u8[>..]&, limit: i64, need: i64) {
    if plain.len < need {
        let cap = min(limit + 16, max(need, max(32768, plain.len * 2)));
        grow_zero_u8(plain, cap);
    }
}

inline fn ensure_plain(d: Reader&, need: i64) {
    ensure_plain_buf(d.plain, d.limit, need);
}

inline fn ensure_lit(d: Reader&, need: i64) {
    if d.lit.len < need {
        let cap = min(d.limit, max(need, max(4096, d.lit.len * 2)));
        grow_zero_u8(d.lit, cap);
    }
}

fn fill_rle(dst: u8[:], b: u8) {
    let n = dst.len;
    if n == 0 { return; }
    if n <= 16 {
        var k: i64 = 0;
        while k < n { dst[k] = b; k += 1; }
        return;
    }
    dst[0] = b; dst[1] = b; dst[2] = b; dst[3] = b;
    dst[4] = b; dst[5] = b; dst[6] = b; dst[7] = b;
    dst[8..16].move_from(dst[0..8]);
    var have: i64 = 16;
    if n >= 32 {
        dst[16..32].move_from(dst[0..16]);
        have = 32;
        while have + 32 <= n && have < 256 {
            dst[have..have + 32].move_from(dst[0..32]);
            have += 32;
        }
    }
    while have < n {
        let step = min(have, n - have);
        dst[have..have + step].move_from(dst[0..step]);
        have += step;
    }
}

// Returns (next_offset, raw_lit_offset, lit_size).
// If raw_lit_offset >= 0, literals live directly in data[raw_lit_offset..raw_lit_offset+lit_size] (zero copy).
// Otherwise literals live in d.lit[..lit_size].
fn read_literals(d: Reader&, data: const u8[:]) -> i64, i64, i64 {
    if data.len == 0 { return -1, -1, 0; }
    let first = data[0] as i64;
    let kind = first & 3;
    let format_code = (first >> 2) & 3;
    if kind < 2 {
        let n = if (format_code & 1) == 0 { 1 } else if format_code == 1 { 2 } else { 3 };
        if n > data.len { return -1, -1, 0; }
        let size = little(data[..n]) >> (if n == 1 { 3 } else { 4 });
        if size > d.limit { return -1, -1, 0; }
        if kind == 1 {
            if n == data.len { return -1, -1, 0; }
            ensure_lit(d, size);
            fill_rle(d.lit[..size], data[n]);
            d.lit_len = size;
            return n + 1, -1, size;
        }
        if n + size > data.len { return -1, -1, 0; }
        d.lit_len = size;
        return n + size, n, size;
    }
    let n = max(3, format_code + 2);
    if n > data.len { return -1, -1, 0; }
    let width = 4 * n - 2;
    let header = little(data[..n]) >> 4;
    let size = header & ((1 << width) - 1);
    let end = n + (header >> width);
    if size > d.limit || end > data.len { return -1, -1, 0; }
    var at = n;
    if kind == 2 {
        let used = read_tree(d.huff, data[at..end]);
        if used < 0 { return -1, -1, 0; }
        at += used;
    }
    ensure_lit(d, size);
    d.lit_len = size;
    if format_code == 0 {
        if !literals(d.huff, data[at..end], d.lit[..size]) { return -1, -1, 0; }
    } else {
        let step = (size + 3) / 4;
        if at + 6 > end || step * 3 > size { return -1, -1, 0; }
        let jump = at;
        let s0 = at + 6;
        let s1 = s0 + little(data[jump..jump + 2]);
        let s2 = s1 + little(data[jump + 2..jump + 4]);
        let s3 = s2 + little(data[jump + 4..jump + 6]);
        if s1 > end || s2 > end || s3 > end { return -1, -1, 0; }
        if !literals4(
            d.huff,
            data[s0..s1], data[s1..s2], data[s2..s3], data[s3..end],
            d.lit[0..step], d.lit[step..2 * step], d.lit[2 * step..3 * step], d.lit[3 * step..size],
        ) { return -1, -1, 0; }
    }
    return end, -1, size;
}

fn build_predef_packed(pre: const u64[:], log: i64, bits: const i64[:], bases: const i64[:]) -> u64[64] {
    var out: u64[64] = [0; 64];
    let n = 1 << log;
    for i in n {
        let s = (pre[i] & 255) as i64;
        out[i] = pack_seq_slot(pre[i], bits[s], bases[s]);
    }
    return out;
}

let PRE_LL_PACKED: u64[64] = build_predef_packed(PRE_LL, 6, codeczs::LL_BITS, codeczs::LL_BASE);
let PRE_ML_PACKED: u64[64] = build_predef_packed(PRE_ML, 6, codeczs::ML_BITS, codeczs::ML_BASE);

inline fn pack_table(f: Fse&, bits: const i64[:], bases: const i64[:]) {
    let n = 1 << f.log;
    for i in n {
        let e = f.slots[i];
        let s = (e & 255) as i64;
        f.slots[i] = pack_seq_slot(e, bits[s], bases[s]);
    }
}

inline fn table(f: Fse&, mode: i64, data: const u8[:], at: i64&, pre: const u64[:],
         log: i64, symbols: i64, max_log: i64, kind: i64) -> bool {
    if mode == 0 {
        ensure_fse_slots(f);
        let n = 1 << log;
        f.slots[..n].move_from(pre[..n]);
        f.log = log;
        return true;
    }
    if mode == 3 { return f.log >= 0 && f.slots.len >= 512; }
    if at >= data.len { return false; }
    if mode == 1 {
        let s = data[at] as i64;
        if s >= symbols { return false; }
        ensure_fse_slots(f);
        var slot = pack_slot(s, 0, 0);
        if kind == 0 { slot = pack_seq_slot(slot, codeczs::LL_BITS[s], codeczs::LL_BASE[s]); }
        else if kind == 2 { slot = pack_seq_slot(slot, codeczs::ML_BITS[s], codeczs::ML_BASE[s]); }
        f.slots[0] = slot;
        f.log = 0;
        at += 1;
        return true;
    }
    let n = read_fse(f, data[at..], symbols, max_log);
    if n < 1 { return false; }
    if kind == 0 { pack_table(f, codeczs::LL_BITS, codeczs::LL_BASE); }
    else if kind == 2 { pack_table(f, codeczs::ML_BITS, codeczs::ML_BASE); }
    at += n;
    return true;
}

inline fn distance(d: Reader&, code: i64, empty: bool) -> i64 {
    var value = code - 3;
    if code <= 3 {
        let which = code + (if empty { 1 } else { 0 });
        if which == 1 { return d.recent[0]; }
        value = if which == 4 { d.recent[0] - 1 } else { d.recent[which - 1] };
        if which != 2 { d.recent[2] = d.recent[1]; }
    } else { d.recent[2] = d.recent[1]; }
    d.recent[1] = d.recent[0];
    d.recent[0] = value;
    return value;
}

// Writes `len` match bytes at plain[start..start+len] (caller ensured capacity).
fn match_bytes_at(plain: u8[:], history: const u8[:], head: i64, start: i64, off: i64, len: i64) {
    let end = start + len;
    var at = start;
    if off > start {
        let n = min(off - start, len);
        var pos = head + start - off;
        if pos < 0 { pos += history.len; }
        let first = min(n, history.len - pos);
        plain[at..at + first].move_from(history[pos..pos + first]);
        at += first;
        if n > first {
            plain[at..at + n - first].move_from(history[..n - first]);
            at += n - first;
        }
        if at == end { return; }
    }
    if off == 1 {
        fill_rle(plain[at..end], plain[at - 1]);
        return;
    }
    let base = at;
    if off == 3 && end - at >= 24 {
        let b0 = plain[at - 3];
        let b1 = plain[at - 2];
        let b2 = plain[at - 1];
        plain[at] = b0; plain[at + 1] = b1; plain[at + 2] = b2;
        plain[at + 3] = b0; plain[at + 4] = b1; plain[at + 5] = b2;
        plain[at + 6] = b0; plain[at + 7] = b1; plain[at + 8] = b2;
        plain[at + 9] = b0; plain[at + 10] = b1; plain[at + 11] = b2;
        plain[at + 12..at + 24].move_from(plain[at..at + 12]);
        var have: i64 = 24;
        let rem_tot = end - at;
        while have + 24 <= rem_tot {
            plain[at + have..at + have + 24].move_from(plain[at..at + 24]);
            have += 24;
        }
        if have < rem_tot {
            plain[at + have..end].move_from(plain[at..at + (rem_tot - have)]);
        }
        return;
    }
    if off < 16 {
        let period = ZR_RLE_PERIOD[off] as i64;
        let seed = min(end - at, period);
        var k: i64 = 0;
        while k < seed { plain[at + k] = plain[at + k - off]; k += 1; }
        var have = seed;
        while have < end - base {
            let n = min(end - base - have, have);
            plain[base + have..base + have + n].move_from(plain[base..base + n]);
            have += n;
        }
        return;
    }
    let src = at - off;
    while at < end {
        let n = min(end - at, at - src);
        plain[at..at + n].move_from(plain[src..src + n]);
        at += n;
    }
}

fn compressed(d: Reader&, data: const u8[:]) -> bool {
    var at, raw_lit_off, lit_total = read_literals(d, data);
    if at < 0 || at >= data.len { return false; }
    var count = data[at] as i64;
    at += 1;
    if count == 0 {
        if at != data.len { return false; }
        ensure_plain(d, lit_total);
        if lit_total > 0 {
            if raw_lit_off >= 0 { d.plain[..lit_total].move_from(data[raw_lit_off..raw_lit_off + lit_total]); }
            else { d.plain[..lit_total].move_from(d.lit[..lit_total]); }
        }
        d.plain_len = lit_total;
        return true;
    }
    if count == 255 {
        if at + 2 > data.len { return false; }
        count = little(data[at..at + 2]) + 32512;
        at += 2;
    } else if count >= 128 {
        if at == data.len { return false; }
        count = (count - 128) * 256 + (data[at] as i64);
        at += 1;
    }
    if count < 1 || at >= data.len || count * 3 + lit_total > d.limit { return false; }
    let flags = data[at] as i64;
    at += 1;
    if (flags & 3) != 0 ||
       !table(d.ll, flags >> 6, data, at, PRE_LL_PACKED, 6, 36, 9, 0) ||
       !table(d.of, (flags >> 4) & 3, data, at, PRE_OF, 5, 32, 8, 1) ||
       !table(d.ml, (flags >> 2) & 3, data, at, PRE_ML_PACKED, 6, 53, 9, 2) { return false; }

    let seq_data = data[at..];
    var bp, bb, bc = rev_init(seq_data);
    if bc < 0 { return false; }
    rev_refill(seq_data, bp, bb, bc);
    var ls = rev_take(bb, bc, d.ll.log);
    var os = rev_take(bb, bc, d.of.log);
    var ms = rev_take(bb, bc, d.ml.log);
    if bc < 0 { return false; }

    let ll_slots = d.ll.slots[..512];
    let of_slots = d.of.slots[..512];
    let ml_slots = d.ml.slots[..512];
    assert(ll_slots.len == 512 && of_slots.len == 512 && ml_slots.len == 512);

    let limit = d.limit;
    let want_cap = limit + 16;
    if d.plain.len < want_cap { grow_zero_u8(d.plain, want_cap); }
    let plen = d.plain.len;
    let out = d.plain[..plen];
    let lits = if raw_lit_off >= 0 { data[raw_lit_off..raw_lit_off + lit_total] } else { d.lit[..lit_total] };
    var lit_at: i64 = 0;
    var ppos: i64 = 0;
    let win = d.window;
    let hlen = d.history.len;
    let last_idx = count - 1;
    var r0 = d.recent[0];
    var r1 = d.recent[1];
    var r2 = d.recent[2];

    var i: i64 = 0;
    while i < count {
        let le = ll_slots[ls & 511];
        let oe = of_slots[os & 511];
        let me = ml_slots[ms & 511];
        let osym = (oe & 255) as i64;
        let mb = ((me >> 32) & 255) as i64;
        let lb = ((le >> 32) & 255) as i64;
        let need_len = osym + mb + lb;
        if bc < need_len || bc < 48 {
            if bp >= 8 && bc >= 0 {
                let tk = (63 - bc) >> 3;
                let w = binary::u64le(seq_data, bp - 8);
                bb = (bb << ((tk * 8) as u64)) | (w >> (((8 - tk) * 8) as u64));
                bp -= tk;
                bc |= 56;
            } else {
                rev_refill(seq_data, bp, bb, bc);
            }
        }
        var code: i64 = 0;
        var mlen: i64 = 0;
        var llen: i64 = 0;
        if bc >= need_len {
            bc -= osym;
            code = (1 << osym) + (((bb >> (bc as u64)) & (((1 as u64) << (osym as u64)) - 1)) as! i64);
            bc -= mb;
            mlen = ((me >> 40) as i64) + (((bb >> (bc as u64)) & (((1 as u64) << (mb as u64)) - 1)) as! i64);
            bc -= lb;
            llen = ((le >> 40) as i64) + (((bb >> (bc as u64)) & (((1 as u64) << (lb as u64)) - 1)) as! i64);
        } else {
            rev_refill(seq_data, bp, bb, bc);
            code = (1 << osym) + rev_take(bb, bc, osym);
            if bc < mb + lb { rev_refill(seq_data, bp, bb, bc); }
            mlen = ((me >> 40) as i64) + rev_take(bb, bc, mb);
            llen = ((le >> 40) as i64) + rev_take(bb, bc, lb);
        }

        if i < last_idx {
            let lnb = ((le >> 8) & 255) as i64;
            let mnb = ((me >> 8) & 255) as i64;
            let onb = ((oe >> 8) & 255) as i64;
            let need_st = lnb + mnb + onb;
            if bc < need_st {
                if bp >= 8 && bc >= 0 {
                    let tk = (63 - bc) >> 3;
                    let w = binary::u64le(seq_data, bp - 8);
                    bb = (bb << ((tk * 8) as u64)) | (w >> (((8 - tk) * 8) as u64));
                    bp -= tk;
                    bc |= 56;
                } else {
                    rev_refill(seq_data, bp, bb, bc);
                }
            }
            if bc >= need_st {
                bc -= lnb;
                ls = (((le >> 16) & 0xffff) as i64) + (((bb >> (bc as u64)) & (((1 as u64) << (lnb as u64)) - 1)) as! i64);
                bc -= mnb;
                ms = (((me >> 16) & 0xffff) as i64) + (((bb >> (bc as u64)) & (((1 as u64) << (mnb as u64)) - 1)) as! i64);
                bc -= onb;
                os = (((oe >> 16) & 0xffff) as i64) + (((bb >> (bc as u64)) & (((1 as u64) << (onb as u64)) - 1)) as! i64);
            } else {
                bc = -1;
            }
        }
        if bc < 0 || lit_at + llen > lit_total || ppos + llen + mlen > limit { return false; }
        if llen > 0 {
            if llen <= 8 && ppos + 8 <= plen && lit_at + 8 <= lit_total {
                out[ppos..ppos + 8].move_from(lits[lit_at..lit_at + 8]);
            } else if llen <= 16 && ppos + 16 <= plen && lit_at + 16 <= lit_total {
                out[ppos..ppos + 16].move_from(lits[lit_at..lit_at + 16]);
            } else if llen <= 8 {
                var k: i64 = 0;
                while k < llen { out[ppos + k] = lits[lit_at + k]; k += 1; }
            } else {
                out[ppos..ppos + llen].move_from(lits[lit_at..lit_at + llen]);
            }
            ppos += llen;
            lit_at += llen;
        }
        var off = code - 3;
        if code <= 3 {
            let which = code + (if llen == 0 { 1 } else { 0 });
            if which == 1 {
                off = r0;
            } else {
                off = if which == 4 { r0 - 1 } else if which == 2 { r1 } else { r2 };
                if which != 2 { r2 = r1; }
                r1 = r0;
                r0 = off;
            }
        } else {
            r2 = r1;
            r1 = r0;
            r0 = off;
        }
        if off < 1 || off > win || off > hlen + ppos { return false; }
        if off <= ppos && off >= 8 && mlen <= 16 && ppos + 16 <= plen {
            let sbase = ppos - off;
            out[ppos..ppos + 8].move_from(out[sbase..sbase + 8]);
            if mlen > 8 {
                out[ppos + 8..ppos + 16].move_from(out[sbase + 8..sbase + 16]);
            }
        } else if off <= ppos && off >= 16 && mlen <= 32 && ppos + 32 <= plen {
            let sbase = ppos - off;
            out[ppos..ppos + 16].move_from(out[sbase..sbase + 16]);
            out[ppos + 16..ppos + 32].move_from(out[sbase + 16..sbase + 32]);
        } else if off <= ppos && off >= mlen {
            if mlen <= 8 {
                let sbase = ppos - off;
                var k: i64 = 0;
                while k < mlen { out[ppos + k] = out[sbase + k]; k += 1; }
            } else {
                out[ppos..ppos + mlen].move_from(out[ppos - off..ppos - off + mlen]);
            }
        } else {
            match_bytes_at(out, d.history, d.head, ppos, off, mlen);
        }
        ppos += mlen;
        i += 1;
    }
    d.recent[0] = r0;
    d.recent[1] = r1;
    d.recent[2] = r2;
    let tail = lit_total - lit_at;
    if bp != 0 || bc != 0 || ppos + tail > limit { return false; }
    if tail > 0 {
        out[ppos..ppos + tail].move_from(lits[lit_at..lit_total]);
        ppos += tail;
    }
    d.plain_len = ppos;
    return true;
}

fn remember_slice(d: Reader&, src: const u8[:]) {
    let slen = src.len;
    if slen == 0 { return; }
    if slen >= d.window {
        if d.history.len < d.window { grow_zero_u8(d.history, d.window); }
        d.history[..d.window].move_from(src[slen - d.window..slen]);
        d.head = 0;
        return;
    }
    let n = min(d.window - d.history.len, slen);
    if n > 0 { d.history.append(src[..n]); }
    let more = slen - n;
    if more == 0 { return; }
    let first = min(more, d.window - d.head);
    d.history[d.head..d.head + first].move_from(src[n..n + first]);
    if first < more { d.history[..more - first].move_from(src[n + first..slen]); }
    d.head = (d.head + more) % d.window;
}

fn remember(d: Reader&) {
    remember_slice(d, d.plain[..d.plain_len]);
}
