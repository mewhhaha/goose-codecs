// Adapted from pen-goose/src/{deflate,brotli}.goose (MIT). See THIRD_PARTY.md.
// Fast Brotli meta-block encoder: 4-byte hash + skip-step + repeat distance +
// deferred Huffman tables + buffered 64-bit BitWriter.
namespace codecbr;

import std;
import binary;
import codecs.support;

struct Bits {
    word: u64 = 0,
    used: u32 = 0,
}

inline fn emit_bits(out: u8[>..]&, bits: Bits&, value: u32, length: u32) {
    bits.word |= (value as u64) << (bits.used as u64);
    bits.used += length;
    while bits.used >= 8 {
        out.push((bits.word & 255) as! u8);
        bits.word >>= 8;
        bits.used -= 8;
    }
}

inline fn reverse_code(v: u32, width: u32) -> u32 {
    return codecdf::reverse_bits(v as i64, width as i64) as! u32;
}

inline fn load32(data: const u8[:], at: i64) -> u32 {
    return binary::u32le(data, at);
}

inline fn hash4(v: u32) -> i64 {
    return ((v * 0x1e35a7bd) >> 19) as i64; // 13-bit (8192 buckets = 32 KiB)
}

// WBITS=16 permits distances up to 2^16 - 16 (RFC 7932 section 9.1).
const DIST_LIMIT: i64 = 65520;
const HASH_SIZE: i64 = 8192;
let BR_ZERO_HEAD: i32[2048] = [0; 2048];

struct Search {
    base: i64 = 65536,
    head: i32[..8192] = [],
    history: u8[..65536] = [],
    hist_len: i64 = 0,
}

inline fn ensure_head(s: Search&) {
    if s.head.len == 0 {
        for _ in 4 { s.head.append(BR_ZERO_HEAD); }
    }
}

fn remember(s: Search&, raw: const u8[:]) {
    let n = raw.len;
    if n >= 65536 {
        s.history.clear();
        s.history.append(raw[n - 65536..n]);
        s.hist_len = 65536;
    } else if s.hist_len + n <= 65536 {
        s.history.append(raw);
        s.hist_len += n;
    } else {
        let keep = 65536 - n;
        s.history[..keep].move_from(s.history[s.hist_len - keep..s.hist_len]);
        s.history.resize(keep);
        s.history.append(raw);
        s.hist_len = 65536;
    }
    s.base += n;
    if s.base > 0x70000000 {
        s.head.clear();
        s.base = 65536;
    }
}

struct BrSymbol {
    count: u32 = 0,
    code: u16 = 0,
    width: u16 = 0,
}

struct BrNode {
    weight: i64 = 0,
    index: i64 = 0,
}

fn br_tree(symbols: BrSymbol[:], out: u8[>..]&, bits: Bits&) {
    var active: i64[4] = [0; 4];
    var count_active: i64 = 0;
    var last: i64 = 0;
    for i in symbols.len {
        if symbols[i].count > 0 {
            if count_active < 4 { active[count_active] = i; }
            count_active += 1;
            last = i;
        }
    }
    let abits = (64 - clz((symbols.len - 1) as u64)) as u32;
    if count_active <= 1 {
        emit_bits(out, bits, 1, 4); // simple prefix code, 1 symbol
        emit_bits(out, bits, last as u32, abits);
        if count_active == 1 {
            symbols[last].code = 0;
            symbols[last].width = 0;
        }
        return;
    }
    if count_active == 2 {
        emit_bits(out, bits, 1 | (1 << 2), 4); // simple prefix code, 2 symbols
        emit_bits(out, bits, active[0] as u32, abits);
        emit_bits(out, bits, active[1] as u32, abits);
        symbols[active[0]].code = 0; symbols[active[0]].width = 1;
        symbols[active[1]].code = 1; symbols[active[1]].width = 1;
        return;
    }
    if count_active == 3 {
        var s0 = active[0]; var s1 = active[1]; var s2 = active[2];
        if symbols[s1].count > symbols[s0].count { let t = s0; s0 = s1; s1 = t; }
        if symbols[s2].count > symbols[s0].count { let t = s0; s0 = s2; s2 = t; }
        if s1 > s2 { let t = s1; s1 = s2; s2 = t; }
        emit_bits(out, bits, 1 | (2 << 2), 4);
        emit_bits(out, bits, s0 as u32, abits);
        emit_bits(out, bits, s1 as u32, abits);
        emit_bits(out, bits, s2 as u32, abits);
        symbols[s0].code = 0; symbols[s0].width = 1;
        symbols[s1].code = 1; symbols[s1].width = 2;
        symbols[s2].code = 3; symbols[s2].width = 2;
        return;
    }
    if count_active == 4 {
        emit_bits(out, bits, 1 | (3 << 2), 4);
        for k in 4 { emit_bits(out, bits, active[k] as u32, abits); }
        emit_bits(out, bits, 0, 1); // all 4 symbols length 2
        symbols[active[0]].code = 0; symbols[active[0]].width = 2;
        symbols[active[1]].code = 2; symbols[active[1]].width = 2;
        symbols[active[2]].code = 1; symbols[active[2]].width = 2;
        symbols[active[3]].code = 3; symbols[active[3]].width = 2;
        return;
    }

    var queue: BrNode[>..] = [];
    var parent: i64[>..] = [];
    var depth: u32[>..] = [];
    var floor: i64 = 1;
    loop {
        queue.clear();
        for i in last + 1 {
            if symbols[i].count > 0 {
                queue.push(BrNode { max(floor, symbols[i].count as i64), i });
            }
        }
        sort(queue) { a, b => a.weight < b.weight || (a.weight == b.weight && a.index < b.index) };
        let leaves = queue.len;
        parent.resize(leaves * 2, 0);
        depth.resize(leaves * 2, 0);
        var leaf: i64 = 0;
        var branch = leaves;
        for _ in leaves - 1 {
            var weight: i64 = 0;
            for _ in 2 {
                var node = branch;
                if leaf < leaves && (branch == queue.len || queue[leaf].weight <= queue[branch].weight) {
                    node = leaf;
                    leaf += 1;
                } else { branch += 1; }
                parent[node] = queue.len;
                weight += queue[node].weight;
            }
            queue.push(BrNode { weight, -1 });
        }
        var i = queue.len - 1;
        depth[i] = 0;
        var width: u32 = 0;
        while i > 0 {
            i -= 1;
            depth[i] = depth[parent[i]] + 1;
            width = max(width, depth[i]);
            if i < leaves { symbols[queue[i].index].width = depth[i] as! u16; }
        }
        if width <= 15 { break; }
        floor *= 2;
    }
    emit_bits(out, bits, 0, 2);
    for i in 18 { emit_bits(out, bits, if i == 6 || i == 8 { 0 } else { 1 }, 2); }
    var next: u32[16] = [0; 16];
    for i in last + 1 {
        let w = symbols[i].width as u32;
        emit_bits(out, bits, reverse_code(w, 4), 4);
        if w > 0 { next[w as i64] += 1; }
    }
    var code: u32 = 0;
    for i in 1..16 {
        let count = next[i];
        next[i] = code;
        code = (code + count) << 1;
    }
    for i in last + 1 {
        let w = symbols[i].width as u32;
        if w > 0 {
            symbols[i].code = reverse_code(next[w as i64], w) as! u16;
            next[w as i64] += 1;
        }
    }
}

const BR_INSERT: i64[24] = [0,1,2,3,4,5,6,8,10,14,18,26,34,50,66,98,130,194,322,578,1090,2114,6210,22594];
const BR_COPY: i64[24] = [2,3,4,5,6,7,8,9,10,12,14,18,22,30,38,54,70,102,134,198,326,582,1094,2118];
const BR_INSERT_BITS: u32[24] = [0,0,0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,7,8,9,10,12,14,24];
const BR_COPY_BITS: u32[24] = [0,0,0,0,0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,7,8,9,10,24];
const BR_GROUP: i64[9] = [2,3,6,4,5,8,7,9,10];

inline fn insert_code(n: i64) -> i64 {
    if n < 6 { return n; }
    if n < 10 { return 6 + ((n - 6) >> 1); }
    if n < 18 { return 8 + ((n - 10) >> 2); }
    if n < 34 { return 10 + ((n - 18) >> 3); }
    if n < 66 { return 12 + ((n - 34) >> 4); }
    if n < 130 { return 14 + ((n - 66) >> 5); }
    if n < 194 { return 16; }
    if n < 322 { return 17; }
    if n < 578 { return 18; }
    if n < 1090 { return 19; }
    if n < 2114 { return 20; }
    if n < 6210 { return 21; }
    if n < 22594 { return 22; }
    return 23;
}

inline fn copy_code(n: i64) -> i64 {
    if n < 10 { return n - 2; }
    if n < 14 { return 8 + ((n - 10) >> 1); }
    if n < 22 { return 10 + ((n - 14) >> 2); }
    if n < 38 { return 12 + ((n - 22) >> 3); }
    if n < 70 { return 14 + ((n - 38) >> 4); }
    if n < 134 { return 16 + ((n - 70) >> 5); }
    if n < 198 { return 18; }
    if n < 326 { return 19; }
    if n < 582 { return 20; }
    if n < 1094 { return 21; }
    if n < 2118 { return 22; }
    return 23;
}

struct BrRun {
    lit_start: i32,
    literals: i32,
    length: u32,
    distance: u16,
    command: u16,
    insert_code: u8,
    copy_code: u8,
    dist_code: u8,
}

fn emit_compressed_block(raw: const u8[:], runs: const BrRun[:], out: u8[>..]&, bits: Bits&) {
    var literals: BrSymbol[256] = [BrSymbol {}; 256];
    var lit_cnt: u32[256] = [0; 256];
    var commands: BrSymbol[704] = [BrSymbol {}; 704];
    var distances: BrSymbol[64] = [BrSymbol {}; 64];

    for run in runs {
        let s = run.lit_start as i64;
        let e = s + (run.literals as i64);
        var p = s;
        while p + 4 <= e {
            lit_cnt[raw[p]] += 1;
            lit_cnt[raw[p + 1]] += 1;
            lit_cnt[raw[p + 2]] += 1;
            lit_cnt[raw[p + 3]] += 1;
            p += 4;
        }
        while p < e {
            lit_cnt[raw[p]] += 1;
            p += 1;
        }
        commands[run.command as i64].count += 1;
        if run.distance > 0 {
            distances[run.dist_code as i64].count += 1;
        }
    }
    for i in 256 { literals[i].count = lit_cnt[i]; }

    emit_bits(out, bits, 0, 3); // non-final, four length nibbles
    emit_bits(out, bits, (raw.len - 1) as u32, 16);
    emit_bits(out, bits, 0, 1); // compressed
    emit_bits(out, bits, 0, 13);
    br_tree(literals, out, bits);
    br_tree(commands, out, bits);
    br_tree(distances, out, bits);

    var lit_cw: u32[256] = [0; 256];
    for i in 256 {
        lit_cw[i] = (literals[i].code as u32) | ((literals[i].width as u32) << 16);
    }

    var w = bits.word;
    var u = bits.used;
    var buf: u8[512] = [0; 512];
    var bp: i64 = 0;
    for run in runs {
        let ins = run.insert_code as i64;
        let copy = run.copy_code as i64;
        let csym = commands[run.command as i64];
        w |= (csym.code as u64) << (u as u64); u += csym.width as u32;
        if u >= 32 {
            buf[bp] = (w & 255) as! u8;
            buf[bp + 1] = ((w >> 8) & 255) as! u8;
            buf[bp + 2] = ((w >> 16) & 255) as! u8;
            buf[bp + 3] = ((w >> 24) & 255) as! u8;
            bp += 4; w >>= 32; u -= 32;
            if bp >= 504 { out.append(buf[..bp]); bp = 0; }
        }
        let ib = BR_INSERT_BITS[ins];
        if ib != 0 {
            w |= (((run.literals as i64) - BR_INSERT[ins]) as! u64) << (u as u64);
            u += ib;
            if u >= 32 {
                buf[bp] = (w & 255) as! u8;
                buf[bp + 1] = ((w >> 8) & 255) as! u8;
                buf[bp + 2] = ((w >> 16) & 255) as! u8;
                buf[bp + 3] = ((w >> 24) & 255) as! u8;
                bp += 4; w >>= 32; u -= 32;
                if bp >= 504 { out.append(buf[..bp]); bp = 0; }
            }
        }
        let cb = BR_COPY_BITS[copy];
        if cb != 0 {
            w |= ((max(2, run.length as i64) - BR_COPY[copy]) as! u64) << (u as u64);
            u += cb;
            if u >= 32 {
                buf[bp] = (w & 255) as! u8;
                buf[bp + 1] = ((w >> 8) & 255) as! u8;
                buf[bp + 2] = ((w >> 16) & 255) as! u8;
                buf[bp + 3] = ((w >> 24) & 255) as! u8;
                bp += 4; w >>= 32; u -= 32;
                if bp >= 504 { out.append(buf[..bp]); bp = 0; }
            }
        }
        var p = run.lit_start as i64;
        let end = p + (run.literals as i64);
        while p + 2 <= end {
            let cw0 = lit_cw[raw[p]];
            w |= ((cw0 & 0xffff) as u64) << (u as u64);
            u += cw0 >> 16;
            let cw1 = lit_cw[raw[p + 1]];
            w |= ((cw1 & 0xffff) as u64) << (u as u64);
            u += cw1 >> 16;
            if u >= 32 {
                buf[bp] = (w & 255) as! u8;
                buf[bp + 1] = ((w >> 8) & 255) as! u8;
                buf[bp + 2] = ((w >> 16) & 255) as! u8;
                buf[bp + 3] = ((w >> 24) & 255) as! u8;
                bp += 4; w >>= 32; u -= 32;
                if bp >= 504 { out.append(buf[..bp]); bp = 0; }
            }
            p += 2;
        }
        if p < end {
            let cw = lit_cw[raw[p]];
            w |= ((cw & 0xffff) as u64) << (u as u64);
            u += cw >> 16;
            if u >= 32 {
                buf[bp] = (w & 255) as! u8;
                buf[bp + 1] = ((w >> 8) & 255) as! u8;
                buf[bp + 2] = ((w >> 16) & 255) as! u8;
                buf[bp + 3] = ((w >> 24) & 255) as! u8;
                bp += 4; w >>= 32; u -= 32;
                if bp >= 504 { out.append(buf[..bp]); bp = 0; }
            }
        }
        if run.distance > 0 {
            let dc = run.dist_code as i64;
            let dsym = distances[dc];
            w |= (dsym.code as u64) << (u as u64); u += dsym.width as u32;
            if dc >= 14 {
                let width = ((dc - 14) >> 1) as u32;
                w |= ((((run.distance as u32) + 3) & ((1 << width) - 1)) as u64) << (u as u64);
                u += width;
            }
            if u >= 32 {
                buf[bp] = (w & 255) as! u8;
                buf[bp + 1] = ((w >> 8) & 255) as! u8;
                buf[bp + 2] = ((w >> 16) & 255) as! u8;
                buf[bp + 3] = ((w >> 24) & 255) as! u8;
                bp += 4; w >>= 32; u -= 32;
                if bp >= 504 { out.append(buf[..bp]); bp = 0; }
            }
        }
    }
    while u >= 8 {
        buf[bp] = (w & 255) as! u8;
        bp += 1; w >>= 8; u -= 8;
        if bp >= 508 { out.append(buf[..bp]); bp = 0; }
    }
    if bp > 0 { out.append(buf[..bp]); }
    bits.word = w;
    bits.used = u;
}

inline fn match_len(a: const u8[:], p1: i64, b: const u8[:], p2: i64, start: i64, limit: i64) -> i64 {
    var n = start;
    if n + 8 <= limit {
        let diff = binary::u64le(a, p1 + n) ^ binary::u64le(b, p2 + n);
        if diff != 0 { return n + ((ctz(diff) >> 3) as i64); }
        n += 8;
        var step: i64 = 16;
        while n + step <= limit && a[p1 + n..p1 + n + step] == b[p2 + n..p2 + n + step] {
            n += step;
            if step < 1024 { step <<= 1; }
        }
        while step >= 16 {
            if n + step <= limit && a[p1 + n..p1 + n + step] == b[p2 + n..p2 + n + step] { n += step; }
            step >>= 1;
        }
        if n + 8 <= limit {
            let d2 = binary::u64le(a, p1 + n) ^ binary::u64le(b, p2 + n);
            if d2 != 0 { return n + ((ctz(d2) >> 3) as i64); }
            n += 8;
        }
    }
    while n < limit && a[p1 + n] == b[p2 + n] { n += 1; }
    return n;
}

// Returns true if compressed block was emitted, false if incompressible (caller emits stored).
fn brotli_block(s: Search&, raw: const u8[:], out: u8[>..]&, bits: Bits&) -> bool {
    ensure_head(s);
    let rlen = raw.len;
    var runs: BrRun[>..] = [];
    let base = s.base;
    let hlen = s.hist_len;
    var start: i64 = 0;
    var at: i64 = 0;
    var last_dist: i64 = 0;
    var matched_total: i64 = 0;
    let stop = rlen - 4;
    var miss: i64 = 0;

    while at <= stop {
        let cur4 = load32(raw, at);
        let h = hash4(cur4);
        let cand = s.head[h] as i64;
        s.head[h] = (base + at) as! i32;
        let dist = (base + at) - cand;
        if cand > 0 && dist > 0 && dist <= DIST_LIMIT {
            var pos = at - dist;
            var n: i64 = 0;
            let limit = rlen - at;
            if pos >= 0 {
                if load32(raw, pos) == cur4 {
                    n = match_len(raw, pos, raw, at, 4, limit);
                }
            } else if -pos <= hlen {
                let hstart = hlen + pos;
                let htail = hlen - hstart;
                if htail >= 4 && load32(s.history, hstart) == cur4 {
                    let m1 = min(limit, htail);
                    n = match_len(s.history, hstart, raw, at, 4, m1);
                    if n == htail && n < limit {
                        n = match_len(raw, -htail, raw, at, n, limit);
                    }
                } else if htail < 4 {
                    var ok = true;
                    for k in 4 {
                        let b = if hstart + k < hlen { s.history[hstart + k] } else { raw[hstart + k - hlen] };
                        if b != raw[at + k] { ok = false; break; }
                    }
                    if ok {
                        n = 4;
                        var rpos = 4 - htail;
                        while n < limit && raw[rpos] == raw[at + n] { n += 1; rpos += 1; }
                    }
                }
            }
            if n >= 4 {
                while at > start && pos > 0 && raw[pos - 1] == raw[at - 1] {
                    at -= 1;
                    pos -= 1;
                    n += 1;
                }
                let count = at - start;
                let ins = insert_code(count);
                let copy = copy_code(n);
                var cmd: i64 = 0;
                var dc: i64 = 0;
                var use_implicit = false;
                if dist == last_dist && ins < 8 && copy < 16 {
                    cmd = (if copy >= 8 { 64 } else { 0 }) + ins * 8 + (copy & 7);
                    use_implicit = true;
                } else {
                    cmd = BR_GROUP[(ins / 8) * 3 + copy / 8] * 64 + (ins & 7) * 8 + (copy & 7);
                    if dist == last_dist {
                        dc = 0;
                    } else {
                        let extra = 62 - clz((dist + 3) as u64);
                        dc = 14 + 2 * extra + (((dist + 3) >> (extra as! i64)) & 1);
                        last_dist = dist;
                    }
                }
                runs.push(BrRun {
                    start as! i32,
                    count as! i32,
                    n as! u32,
                    if use_implicit { 0 } else { dist as! u16 },
                    cmd as! u16,
                    ins as! u8,
                    copy as! u8,
                    dc as! u8,
                });
                matched_total += n;
                at += n;
                start = at;
                miss = 0;
                if at - 2 <= stop && at >= 2 {
                    s.head[hash4(load32(raw, at - 2))] = (base + at - 2) as! i32;
                }
                continue;
            }
        }
        miss += 1;
        at += 1 + (miss >> 4);
        if matched_total == 0 && miss >= 256 {
            at += (miss >> 3);
        }
    }

    if matched_total * 32 < rlen { return false; }

    if start < rlen {
        let count = rlen - start;
        let ins = insert_code(count);
        let cmd = BR_GROUP[(ins / 8) * 3] * 64 + (ins & 7) * 8;
        runs.push(BrRun { start as! i32, count as! i32, 0, 0, cmd as! u16, ins as! u8, 0, 0 });
    }

    emit_compressed_block(raw, runs, out, bits);
    return true;
}
