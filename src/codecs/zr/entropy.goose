// RFC 8878 section 4. Algorithms informed by Go internal/zstd. See THIRD_PARTY.md.
namespace zsread;
import std;
import binary;

inline fn little(data: const u8[:]) -> i64 {
    var n: i64 = 0;
    for b, i in data { n |= (b as i64) << (8 * i); }
    return n;
}

// Positions count remaining bits when reading short reverse streams (FSE weights),
// or consumed bits in the forward normalized-count header.
struct Bits {
    data: const u8[:],
    pos: i64 = 0,
    bad: bool = false,
}

fn reverse(data: const u8[:]) -> Bits {
    var b = Bits { data: data, .. };
    if data.len == 0 || data[data.len - 1] == 0 { b.bad = true; return b; }
    b.pos = 8 * data.len - 1;
    while ((data[data.len - 1] as i64) >> (b.pos & 7)) == 0 { b.pos -= 1; }
    return b;
}

inline fn extract(b: const Bits&, start: i64, n: i64) -> i64 {
    if n == 0 { return 0; }
    let i = start >> 3;
    let off = start & 7;
    var value = b.data[i] as i64;
    if off + n > 8 { value |= (b.data[i + 1] as i64) << 8; }
    if off + n > 16 { value |= (b.data[i + 2] as i64) << 16; }
    if off + n > 24 { value |= (b.data[i + 3] as i64) << 24; }
    if off + n > 32 { value |= (b.data[i + 4] as i64) << 32; }
    return (value >> off) & ((1 << n) - 1);
}

inline fn pop(b: Bits&, n: i64) -> i64 {
    if n > b.pos { b.bad = true; return 0; }
    b.pos -= n;
    return extract(b, b.pos, n);
}

inline fn forward(b: Bits&, n: i64) -> i64 {
    if b.pos + n > b.data.len * 8 { b.bad = true; return 0; }
    b.pos += n;
    return extract(b, b.pos - n, n);
}

// Fast 64-bit reverse bitbuffer helpers for Huffman literals and FSE sequences.
// `bc < 0` is sticky on underflow.
inline fn rev_init(data: const u8[:]) -> i64, u64, i64 {
    if data.len == 0 { return 0, 0, -1; }
    let last = data[data.len - 1] as u64;
    if last == 0 { return 0, 0, -1; }
    let top = (63 - clz(last)) as i64;
    let bb = last & (((1 as u64) << (top as u64)) - 1);
    return data.len - 1, bb, top;
}

inline fn rev_refill(data: const u8[:], bp: i64&, bb: u64&, bc: i64&) {
    if bc >= 0 && bc <= 32 {
        if bp >= 8 {
            let take = (63 - bc) >> 3;
            let w = binary::u64le(data, bp - 8);
            bb = (bb << ((take * 8) as u64)) | (w >> (((8 - take) * 8) as u64));
            bp -= take;
            bc |= 56;
        } else {
            while bp > 0 && bc <= 56 {
                bp -= 1;
                bb = (bb << 8) | (data[bp] as u64);
                bc += 8;
            }
        }
    }
}

inline fn rev_take(bb: u64, bc: i64&, n: i64) -> i64 {
    if n == 0 { return 0; }
    bc -= n;
    if bc < 0 { return 0; }
    return ((bb >> (bc as u64)) & (((1 as u64) << (n as u64)) - 1)) as! i64;
}

// Compact packed FSE slot (u64):
//   bits  0..7 : symbol
//   bits  8..15: width (number of FSE state bits)
//   bits 16..31: next-state base
//   bits 32..39: optional extra bits (LL_BITS / ML_BITS)
//   bits 40..63: optional base value (LL_BASE / ML_BASE)
// Bounded vector avoids scalar zero-init loops on Reader construction.
struct Fse {
    log: i64 = -1,
    slots: u64[..512] = [],
}

inline fn pack_slot(sym: i64, width: i64, base: i64) -> u64 {
    return (sym as! u64) | ((width as! u64) << 8) | ((base as! u64) << 16);
}

inline fn pack_seq_slot(slot: u64, extra: i64, base_val: i64) -> u64 {
    return (slot & 0xffffffff) | ((extra as! u64) << 32) | ((base_val as! u64) << 40);
}

let ZR_ZERO_U64: u64[512] = [0; 512];
let ZR_ZERO_U16: u16[2048] = [0; 2048];

inline fn ensure_fse_slots(t: Fse&) {
    if t.slots.len < 512 {
        t.slots.clear();
        t.slots.append(ZR_ZERO_U64);
    }
}

fn spread(t: Fse&, norm: const i64[:], log: i64) -> bool {
    let size = 1 << log;
    let stride = (size >> 1) + (size >> 3) + 3;
    var tail = size;
    var next: i64[256] = [0; 256];
    var syms: u8[512] = [0; 512];
    var sum: i64 = 0;
    for p, s in norm {
        sum += abs(p);
        if sum > size { return false; }
        next[s] = abs(p);
        if p == -1 { tail -= 1; syms[tail] = s as! u8; }
    }
    if sum != size { return false; }
    var pos: i64 = 0;
    for p, s in norm {
        if p <= 0 { continue; }
        for _ in p {
            syms[pos] = s as! u8;
            loop {
                pos = (pos + stride) & (size - 1);
                if pos < tail { break; }
            }
        }
    }
    ensure_fse_slots(t);
    for i in size {
        let s = syms[i] as i64;
        var value = next[s];
        if value == 0 { return false; }
        next[s] += 1;
        var width: i64 = 0;
        while value < size { value <<= 1; width += 1; }
        t.slots[i] = pack_slot(s, width, value - size);
    }
    t.log = log;
    return true;
}

fn build_predef(norm: const i64[:], log: i64) -> u64[64] {
    var f = Fse {};
    assert(spread(f, norm, log));
    var out: u64[64] = [0; 64];
    let n = 1 << log;
    for i in n { out[i] = f.slots[i]; }
    return out;
}

// Precomputed RFC 8878 §3.1.1.3.2.2 predefined FSE decode tables (64 / 32 / 64 slots).
let PRE_LL_NORM = [4,3,2,2,2,2,2,2,2,2,2,2,2,1,1,1,2,2,2,2,2,2,2,2,2,3,2,1,1,1,1,1,-1,-1,-1,-1];
let PRE_OF_NORM = [1,1,1,1,1,1,2,2,2,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,-1,-1,-1,-1,-1];
let PRE_ML_NORM = [1,4,3,2,2,2,2,2,2,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,-1,-1,-1,-1,-1,-1,-1];
let PRE_LL: u64[64] = build_predef(PRE_LL_NORM, 6);
let PRE_OF: u64[64] = build_predef(PRE_OF_NORM, 5);
let PRE_ML: u64[64] = build_predef(PRE_ML_NORM, 6);

// Return the byte offset of the first byte following the FSE description.
fn read_fse(t: Fse&, data: const u8[:], symbols: i64, max_log: i64) -> i64 {
    var b = Bits { data: data, .. };
    let log = forward(b, 4) + 5;
    if log > max_log { return -1; }
    var norm: i64[256] = [0; 256];
    var left = 1 << log;
    var width = log;
    var i: i64 = 0;
    while left > 0 {
        if i >= symbols || b.bad { return -1; }
        while (1 << width) > left + 1 { width -= 1; }
        let split = (2 << width) - 2 - left;
        var val = forward(b, width);
        if val >= split && forward(b, 1) != 0 { val += (1 << width) - split; }
        norm[i] = val - 1;
        left -= abs(norm[i]);
        i += 1;
        if val == 1 {
            loop {
                let run = forward(b, 2);
                i += run;
                if run < 3 { break; }
            }
        }
    }
    if b.bad || left != 0 || !spread(t, norm[..i], log) { return -1; }
    return (b.pos + 7) >> 3;
}

// Packed 1-lookup Huffman table: low byte = symbol, high byte = bit width.
// Bounded vector avoids scalar zero-init loops when blocks use raw/RLE literals.
struct Huffman {
    log: i64 = 0,
    table: u16[..2048] = [],
}

fn weight_stream(data: const u8[:], weights: u8[:]) -> i64 {
    var f = Fse {};
    let n = read_fse(f, data, 12, 6);
    if n <= 0 || n >= data.len { return -1; }
    var b = reverse(data[n..]);
    var first = pop(b, f.log);
    var second = pop(b, f.log);
    var count: i64 = 0;
    while count < 254 && !b.bad {
        let e = f.slots[first];
        let sym = (e & 255) as! u8;
        let w = ((e >> 8) & 255) as i64;
        let base = (e >> 16) as i64;
        weights[count] = sym;
        count += 1;
        if w > b.pos {
            weights[count] = (f.slots[second] & 255) as! u8;
            return count + 1;
        }
        first = second;
        second = base + pop(b, w);
    }
    return -1;
}

fn read_tree(h: Huffman&, data: const u8[:]) -> i64 {
    if data.len < 2 { return -1; }
    var weights: u8[256] = [0; 256];
    let hdr = data[0] as i64;
    var n: i64 = 0;
    var used: i64 = 1;
    if hdr >= 128 {
        n = hdr - 127;
        used += (n + 1) / 2;
        if used > data.len { return -1; }
        for i in n {
            let v = data[1 + i / 2];
            weights[i] = if (i & 1) == 0 { v >> 4 } else { v & 15 };
        }
    } else {
        used += hdr;
        if used > data.len { return -1; }
        n = weight_stream(data[1..used], weights);
        if n < 1 { return -1; }
    }
    var total: i64 = 0;
    var counts: i64[12] = [0; 12];
    for w in weights[..n] {
        if w > 11 { return -1; }
        if w > 0 { total += 1 << ((w as i64) - 1); counts[w as i64] += 1; }
    }
    if total == 0 || total >= 2048 { return -1; }
    var log: i64 = 1;
    while (1 << log) <= total { log += 1; }
    let rest = (1 << log) - total;
    if (rest & (rest - 1)) != 0 { return -1; }
    var last: i64 = 1;
    while (1 << (last - 1)) < rest { last += 1; }
    weights[n] = last as! u8;
    counts[last] += 1;
    if counts[1] < 2 || (counts[1] & 1) != 0 { return -1; }
    var base: i64 = 0;
    for w in 1..12 {
        let start = base;
        base += counts[w] << (w - 1);
        counts[w] = start;
    }
    if h.table.len < 2048 {
        h.table.clear();
        h.table.append(ZR_ZERO_U16);
    }
    for weight, s in weights[..n + 1] {
        let w = weight as i64;
        if w == 0 { continue; }
        let start = counts[w];
        let stop = start + (1 << (w - 1));
        counts[w] = stop;
        let entry = ((s as! u16) | (((log + 1 - w) as! u16) << 8));
        var k = start;
        while k < stop {
            h.table[k] = entry;
            k += 1;
        }
    }
    h.log = log;
    return used;
}

fn literals_tail(tab: const u16[:], log: i64, mask: u64, data: const u8[:], bp0: i64, bb0: u64, bc0: i64, out: u8[:], i0: i64) -> bool {
    var bp = bp0;
    var bb = bb0;
    var bc = bc0;
    var i = i0;
    let olen = out.len;
    while i < olen {
        while bp > 0 && bc <= 56 {
            bp -= 1;
            bb = (bb << 8) | (data[bp] as u64);
            bc += 8;
        }
        var k: i64 = 0;
        if bc >= log {
            k = (((bb >> ((bc - log) as u64)) & mask) & 2047) as i64;
        } else {
            let lmask = ((1 as u64) << (bc as u64)) - 1;
            k = (((bb & lmask) << ((log - bc) as u64)) & 2047) as i64;
        }
        let e = tab[k];
        bc -= (e >> 8) as i64;
        if bc < 0 { return false; }
        out[i] = (e & 255) as! u8;
        i += 1;
    }
    return bp == 0 && bc == 0;
}

fn literals(h: const Huffman&, data: const u8[:], out: u8[:]) -> bool {
    let log = h.log;
    if log == 0 || h.table.len < 2048 { return false; }
    let tab = h.table[..2048];
    assert(tab.len == 2048);
    var bp, bb, bc = rev_init(data);
    if bc < 0 { return false; }
    let mask = ((1 as u64) << (log as u64)) - 1;
    let olen = out.len;
    var i: i64 = 0;
    // Fast 4x-unrolled loop with 64-bit refill (max 4*11 = 44 bits).
    while i + 4 <= olen {
        if bc < 45 {
            if bp >= 8 {
                let take = (63 - bc) >> 3;
                let w = binary::u64le(data, bp - 8);
                bb = (bb << ((take * 8) as u64)) | (w >> (((8 - take) * 8) as u64));
                bp -= take;
                bc |= 56;
            } else {
                while bp > 0 && bc <= 56 {
                    bp -= 1;
                    bb = (bb << 8) | (data[bp] as u64);
                    bc += 8;
                }
                if bc < 45 { break; }
            }
        }
        let e0 = tab[(((bb >> ((bc - log) as u64)) & mask) & 2047) as i64];
        bc -= (e0 >> 8) as i64;
        out[i] = (e0 & 255) as! u8;
        let e1 = tab[(((bb >> ((bc - log) as u64)) & mask) & 2047) as i64];
        bc -= (e1 >> 8) as i64;
        out[i + 1] = (e1 & 255) as! u8;
        let e2 = tab[(((bb >> ((bc - log) as u64)) & mask) & 2047) as i64];
        bc -= (e2 >> 8) as i64;
        out[i + 2] = (e2 & 255) as! u8;
        let e3 = tab[(((bb >> ((bc - log) as u64)) & mask) & 2047) as i64];
        bc -= (e3 >> 8) as i64;
        out[i + 3] = (e3 & 255) as! u8;
        i += 4;
    }
    return literals_tail(tab, log, mask, data, bp, bb, bc, out, i);
}

// 4-stream interleaved Zstd Huffman decoder: decodes all 4 independent streams
// in lockstep (4x ILP on dependent table lookups + bit shifts).
fn literals4(
    h: const Huffman&,
    d0: const u8[:], d1: const u8[:], d2: const u8[:], d3: const u8[:],
    o0: u8[:], o1: u8[:], o2: u8[:], o3: u8[:],
) -> bool {
    let log = h.log;
    if log == 0 || h.table.len < 2048 { return false; }
    let tab = h.table[..2048];
    assert(tab.len == 2048);
    var bp0, bb0, bc0 = rev_init(d0);
    var bp1, bb1, bc1 = rev_init(d1);
    var bp2, bb2, bc2 = rev_init(d2);
    var bp3, bb3, bc3 = rev_init(d3);
    if bc0 < 0 || bc1 < 0 || bc2 < 0 || bc3 < 0 { return false; }
    let mask = (((1 as u64) << (log as u64)) - 1) & 2047;
    let common = min(min(o0.len, o1.len), min(o2.len, o3.len));
    var i: i64 = 0;
    while i + 4 <= common {
        if bc0 < 45 {
            if bp0 < 8 { break; }
            let t0 = (63 - bc0) >> 3;
            let w0 = binary::u64le(d0, bp0 - 8);
            bb0 = (bb0 << ((t0 * 8) as u64)) | (w0 >> (((8 - t0) * 8) as u64));
            bp0 -= t0; bc0 |= 56;
        }
        if bc1 < 45 {
            if bp1 < 8 { break; }
            let t1 = (63 - bc1) >> 3;
            let w1 = binary::u64le(d1, bp1 - 8);
            bb1 = (bb1 << ((t1 * 8) as u64)) | (w1 >> (((8 - t1) * 8) as u64));
            bp1 -= t1; bc1 |= 56;
        }
        if bc2 < 45 {
            if bp2 < 8 { break; }
            let t2 = (63 - bc2) >> 3;
            let w2 = binary::u64le(d2, bp2 - 8);
            bb2 = (bb2 << ((t2 * 8) as u64)) | (w2 >> (((8 - t2) * 8) as u64));
            bp2 -= t2; bc2 |= 56;
        }
        if bc3 < 45 {
            if bp3 < 8 { break; }
            let t3 = (63 - bc3) >> 3;
            let w3 = binary::u64le(d3, bp3 - 8);
            bb3 = (bb3 << ((t3 * 8) as u64)) | (w3 >> (((8 - t3) * 8) as u64));
            bp3 -= t3; bc3 |= 56;
        }
        let a0 = tab[((bb0 >> ((bc0 - log) as u64)) & mask) as i64];
        let a1 = tab[((bb1 >> ((bc1 - log) as u64)) & mask) as i64];
        let a2 = tab[((bb2 >> ((bc2 - log) as u64)) & mask) as i64];
        let a3 = tab[((bb3 >> ((bc3 - log) as u64)) & mask) as i64];
        bc0 -= (a0 >> 8) as i64;
        bc1 -= (a1 >> 8) as i64;
        bc2 -= (a2 >> 8) as i64;
        bc3 -= (a3 >> 8) as i64;
        o0[i] = (a0 & 255) as! u8;
        o1[i] = (a1 & 255) as! u8;
        o2[i] = (a2 & 255) as! u8;
        o3[i] = (a3 & 255) as! u8;

        let b0 = tab[((bb0 >> ((bc0 - log) as u64)) & mask) as i64];
        let b1 = tab[((bb1 >> ((bc1 - log) as u64)) & mask) as i64];
        let b2 = tab[((bb2 >> ((bc2 - log) as u64)) & mask) as i64];
        let b3 = tab[((bb3 >> ((bc3 - log) as u64)) & mask) as i64];
        bc0 -= (b0 >> 8) as i64;
        bc1 -= (b1 >> 8) as i64;
        bc2 -= (b2 >> 8) as i64;
        bc3 -= (b3 >> 8) as i64;
        o0[i + 1] = (b0 & 255) as! u8;
        o1[i + 1] = (b1 & 255) as! u8;
        o2[i + 1] = (b2 & 255) as! u8;
        o3[i + 1] = (b3 & 255) as! u8;

        let c0 = tab[((bb0 >> ((bc0 - log) as u64)) & mask) as i64];
        let c1 = tab[((bb1 >> ((bc1 - log) as u64)) & mask) as i64];
        let c2 = tab[((bb2 >> ((bc2 - log) as u64)) & mask) as i64];
        let c3 = tab[((bb3 >> ((bc3 - log) as u64)) & mask) as i64];
        bc0 -= (c0 >> 8) as i64;
        bc1 -= (c1 >> 8) as i64;
        bc2 -= (c2 >> 8) as i64;
        bc3 -= (c3 >> 8) as i64;
        o0[i + 2] = (c0 & 255) as! u8;
        o1[i + 2] = (c1 & 255) as! u8;
        o2[i + 2] = (c2 & 255) as! u8;
        o3[i + 2] = (c3 & 255) as! u8;

        let e0 = tab[((bb0 >> ((bc0 - log) as u64)) & mask) as i64];
        let e1 = tab[((bb1 >> ((bc1 - log) as u64)) & mask) as i64];
        let e2 = tab[((bb2 >> ((bc2 - log) as u64)) & mask) as i64];
        let e3 = tab[((bb3 >> ((bc3 - log) as u64)) & mask) as i64];
        bc0 -= (e0 >> 8) as i64;
        bc1 -= (e1 >> 8) as i64;
        bc2 -= (e2 >> 8) as i64;
        bc3 -= (e3 >> 8) as i64;
        o0[i + 3] = (e0 & 255) as! u8;
        o1[i + 3] = (e1 & 255) as! u8;
        o2[i + 3] = (e2 & 255) as! u8;
        o3[i + 3] = (e3 & 255) as! u8;
        i += 4;
    }
    return literals_tail(tab, log, mask, d0, bp0, bb0, bc0, o0, i)
        && literals_tail(tab, log, mask, d1, bp1, bb1, bc1, o1, i)
        && literals_tail(tab, log, mask, d2, bp2, bb2, bc2, o2, i)
        && literals_tail(tab, log, mask, d3, bp3, bb3, bc3, o3, i);
}
