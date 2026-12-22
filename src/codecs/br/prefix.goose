namespace brread;

import std;
import codecs.support;

// RFC 7932 sections 2 and 3. Cursor failures remain local to one grammar
// production. The caller rolls back at most two trees on fragmented input.
struct Input {
    bytes: u8[..4096] = [],
    bit: i64 = 0,
    short: bool = false,
}

inline fn take(b: Input&, n: i64) -> i64 {
    if n == 0 { return 0; }
    let bit = b.bit;
    let total = b.bytes.len * 8;
    if bit + n > total { b.short = true; return 0; }
    let pos = bit >> 3;
    let shift = bit & 7;
    var word: u64 = 0;
    if pos + 4 <= b.bytes.len {
        word = (b.bytes[pos] as u64)
            | ((b.bytes[pos + 1] as u64) << 8)
            | ((b.bytes[pos + 2] as u64) << 16)
            | ((b.bytes[pos + 3] as u64) << 24);
        if shift + n > 32 {
            word |= (b.bytes[pos + 4] as u64) << 32;
        }
    } else {
        var k: i64 = 0;
        while pos + k < b.bytes.len {
            word |= (b.bytes[pos + k] as u64) << ((k * 8) as u64);
            k += 1;
        }
    }
    b.bit = bit + n;
    return ((word >> (shift as u64)) & (((1 as u64) << (n as u64)) - 1)) as! i64;
}

inline fn align_zero(b: Input&) -> bool { take(b, (8 - (b.bit & 7)) & 7) == 0 }

fn count_code(b: Input&) -> i64 {
    if take(b, 1) == 0 { return 1; }
    let n = take(b, 3);
    return 1 + (1 << n) + take(b, n);
}

// Two-level LSB-first Huffman LUT (9-bit primary + variable-width 2nd-level subtable).
// table[bits & 511]:
//   0                 => invalid
//   bit 31 == 0       => direct hit: (sym << 4) | len (len in 1..9)
//   0xffffffff        => overflow fallback to symbol_slow_bits
//   otherwise         => subtable: (1<<31) | (sub_base << 6) | sub_mask
// sub[sub_base + ((bits >> 9) & sub_mask)]:
//   (sym << 4) | total_len (total_len in 10..15)
const LUT_BITS: i64 = 9;
const LUT_SIZE: i64 = 512;
const LUT_MASK: u64 = 511;
const LUT_SUB_BIT: u32 = 0x80000000;
const LUT_SLOW: u32 = 0xffffffff;
const LUT_SUB_CAP: i64 = 1536;

let BR_ZERO_U32_512: u32[512] = [0; 512];
let BR_ZERO_U16_704: u16[704] = [0; 704];
let BR_ZERO_U16_1536: u16[1536] = [0; 1536];

struct Tree {
    count: i16[16] = [0; 16],
    symbols: u16[..704] = [],
    table: u32[..512] = [],
    sub: u16[..1536] = [],
    single: i64 = -1,
}

fn build(t: Tree&, lengths: const u8[:], allow_single: bool) -> bool {
    t.single = -1;
    for i in 16 { t.count[i] = 0; }
    var num: i64 = 0;
    var last: i64 = 0;
    for n, i in lengths {
        if n == 0 { continue; }
        t.count[n] += 1;
        num += 1;
        last = i;
    }
    if num == 1 && allow_single {
        t.single = last;
        return true;
    }
    var space: i64 = 1;
    var start: i64[16] = [0; 16];
    var next: i64[16] = [0; 16];
    var code: i64 = 0;
    for i in 1..16 {
        space = 2 * space - (t.count[i] as i64);
        if space < 0 { return false; }
        start[i] = start[i - 1] + (t.count[i - 1] as i64);
        code = (code + (t.count[i - 1] as i64)) << 1;
        next[i] = code;
    }
    if space != 0 { return false; }
    if t.table.len == 0 { t.table.append(BR_ZERO_U32_512); }
    var long_syms: u16[..704] = [];
    var long_codes: u16[..704] = [];
    var long_lens: u8[..704] = [];
    var need_syms = false;
    for i in 10..16 { if t.count[i] != 0 { need_syms = true; break; } }
    if need_syms && t.symbols.len == 0 { t.symbols.append(BR_ZERO_U16_704); }
    for n, i in lengths {
        if n != 0 {
            let l = n as i64;
            if need_syms {
                t.symbols[start[l]] = i as! u16;
                start[l] += 1;
            }
            let c = next[l];
            next[l] += 1;
            if l <= LUT_BITS {
                let r = codecdf::reverse_bits(c, l);
                let entry = ((i << 4) | l) as! u32;
                let step = 1 << l;
                var k = r;
                while k < LUT_SIZE {
                    t.table[k] = entry;
                    k += step;
                }
            } else {
                long_syms.push(i as! u16);
                long_codes.push(c as! u16);
                long_lens.push(l as! u8);
            }
        }
    }
    let nlong = long_syms.len;
    if nlong > 0 {
        if t.sub.len == 0 { t.sub.append(BR_ZERO_U16_1536); }
        var sub_max: u8[512] = [0; 512];
        for j in nlong {
            let c = long_codes[j] as i64;
            let l = long_lens[j] as i64;
            let pfx = codecdf::reverse_bits(c >> (l - LUT_BITS), LUT_BITS);
            let extra = (l - LUT_BITS) as! u8;
            if extra > sub_max[pfx] { sub_max[pfx] = extra; }
        }
        var sub_pos: i64 = 0;
        for pfx in LUT_SIZE {
            let sb = sub_max[pfx] as i64;
            if sb != 0 {
                let ssize = 1 << sb;
                if sub_pos + ssize <= LUT_SUB_CAP {
                    t.table[pfx] = LUT_SUB_BIT | ((sub_pos as! u32) << 6) | ((ssize - 1) as! u32);
                    sub_pos += ssize;
                } else {
                    t.table[pfx] = LUT_SLOW;
                }
            }
        }
        for j in nlong {
            let sym = long_syms[j] as i64;
            let c = long_codes[j] as i64;
            let l = long_lens[j] as i64;
            let pfx = codecdf::reverse_bits(c >> (l - LUT_BITS), LUT_BITS);
            let te = t.table[pfx];
            if te == LUT_SLOW { continue; }
            let sub_base = ((te >> 6) & 0x7fff) as i64;
            let ssize = ((te & 63) as i64) + 1;
            let sl = l - LUT_BITS;
            let rem = codecdf::reverse_bits(c & ((1 << sl) - 1), sl);
            let entry = ((sym << 4) | l) as! u16;
            let step = 1 << sl;
            var k = rem;
            while k < ssize {
                t.sub[sub_base + k] = entry;
                k += step;
            }
        }
    }
    return true;
}

inline fn symbol_slow_bits(t: const Tree&, bits: u64, avail: i64) -> i64, i64 {
    var code: i64 = 0;
    var index: i64 = 0;
    for i in 1..16 {
        if i > avail { return -1, 0; }
        code = (code << 1) | (((bits >> ((i - 1) as u64)) & 1) as! i64);
        let cnt = t.count[i] as i64;
        if code < cnt { return t.symbols[index + code] as i64, i; }
        code -= cnt;
        index += cnt;
    }
    return -2, 0;
}

fn symbol(b: Input&, t: const Tree&) -> i64 {
    if t.single >= 0 { return t.single; }
    let bit = b.bit;
    let total = b.bytes.len * 8;
    let avail = total - bit;
    if avail <= 0 { b.short = true; return 0; }
    let pos = bit >> 3;
    let shift = bit & 7;
    var word: u64 = 0;
    if pos + 3 <= b.bytes.len {
        word = (b.bytes[pos] as u64)
            | ((b.bytes[pos + 1] as u64) << 8)
            | ((b.bytes[pos + 2] as u64) << 16);
    } else {
        var k: i64 = 0;
        while pos + k < b.bytes.len {
            word |= (b.bytes[pos + k] as u64) << ((k * 8) as u64);
            k += 1;
        }
    }
    let bits = word >> (shift as u64);
    let e = t.table[(bits & LUT_MASK) as i64];
    if (e & LUT_SUB_BIT) == 0 && e != 0 {
        let len = (e & 15) as i64;
        if len > avail { b.short = true; return 0; }
        b.bit = bit + len;
        return (e >> 4) as i64;
    }
    let sym, slen = symbol_slow_bits(t, bits, avail);
    if sym < 0 { b.short = true; return 0; }
    b.bit = bit + slen;
    return sym;
}

let ORDER: i64[18] = [1,2,3,4,0,5,17,6,16,7,8,9,10,11,12,13,14,15];

fn code_length(b: Input&) -> i64 {
    let a = take(b, 2);
    if a == 0 { return 0; }
    if a == 1 { return 4; }
    if a == 2 { return 3; }
    if take(b, 1) == 0 { return 2; }
    return 1 + 4 * take(b, 1);
}

fn tree(b: Input&, t: Tree&, alphabet: i64) -> bool {
    var lengths: u8[704] = [0; 704];
    let skip = take(b, 2);
    if skip == 1 {
        let n = take(b, 2) + 1;
        var width: i64 = 0;
        while (1 << width) < alphabet { width += 1; }
        var ids: i64[4] = [0; 4];
        for i in n {
            let id = take(b, width);
            if id >= alphabet || lengths[id] != 0 { return false; }
            ids[i] = id;
            lengths[id] = 1;
        }
        if n == 3 { lengths[ids[1]] = 2; lengths[ids[2]] = 2; }
        if n == 4 {
            if take(b, 1) == 0 { for i in 4 { lengths[ids[i]] = 2; } }
            else { lengths[ids[1]] = 2; lengths[ids[2]] = 3; lengths[ids[3]] = 3; }
        }
        return !b.short && build(t, lengths[..alphabet], true);
    }

    var pre: u8[18] = [0; 18];
    var left: i64 = 32;
    var pre_cnt: i64 = 0;
    var pre_last: i64 = 0;
    for i in skip..18 {
        let n = code_length(b);
        if b.short { return false; }
        let sym_i = ORDER[i];
        pre[sym_i] = n as u8;
        if n > 0 {
            left -= 32 >> n;
            pre_cnt += 1;
            pre_last = sym_i;
        }
        if left <= 0 { break; }
    }
    // Build a tiny 32-byte 5-bit LUT for the 18-symbol code-length alphabet (max length 5 bits).
    // Avoids zero-initializing a 2.5 KiB Tree on every Huffman table header.
    var cl_lut: u8[32] = [0; 32];
    if pre_cnt == 1 {
        let v = ((pre_last << 3) | 0) as! u8;
        for k in 32 { cl_lut[k] = v; }
    } else {
        if left != 0 { return false; }
        var cnt: i64[6] = [0; 6];
        for i in 18 { if pre[i] > 0 { cnt[pre[i]] += 1; } }
        var next_c: i64[6] = [0; 6];
        var code: i64 = 0;
        for i in 1..6 {
            code = (code + cnt[i - 1]) << 1;
            next_c[i] = code;
        }
        for i in 18 {
            let l = pre[i] as i64;
            if l > 0 {
                let r = codecdf::reverse_bits(next_c[l], l);
                next_c[l] += 1;
                let entry = ((i << 3) | l) as! u8;
                let step = 1 << l;
                var k = r;
                while k < 32 { cl_lut[k] = entry; k += step; }
            }
        }
    }
    left = 32768;
    var pos: i64 = 0;
    var previous: i64 = 8;
    var repeated: i64 = -1;
    var run: i64 = 0;
    while pos < alphabet && left > 0 {
        var sym: i64 = 0;
        if pre_cnt == 1 {
            sym = pre_last;
        } else {
            let bit = b.bit;
            let avail = b.bytes.len * 8 - bit;
            if avail <= 0 { b.short = true; return false; }
            let bp = bit >> 3;
            var word: u64 = b.bytes[bp] as u64;
            if bp + 1 < b.bytes.len { word |= (b.bytes[bp + 1] as u64) << 8; }
            let entry = cl_lut[((word >> ((bit & 7) as u64)) & 31) as i64];
            let l = (entry & 7) as i64;
            if l == 0 || l > avail { b.short = true; return false; }
            b.bit = bit + l;
            sym = (entry >> 3) as i64;
        }
        var n = sym;
        var count: i64 = 1;
        if sym < 16 {
            run = 0;
            if n != 0 { previous = n; }
        } else {
            n = if sym == 16 { previous } else { 0 };
            if n != repeated { run = 0; repeated = n; }
            let extra = sym - 14;
            let old = run;
            if run != 0 { run = (run - 2) << extra; }
            run += 3 + take(b, extra);
            count = run - old;
        }
        if count > alphabet - pos || b.short { return false; }
        if n > 0 {
            left -= count * (32768 >> n);
            if left < 0 { return false; }
            for i in count { lengths[pos + i] = n as u8; }
        }
        pos += count;
    }
    return left == 0 && build(t, lengths[..alphabet], false);
}
