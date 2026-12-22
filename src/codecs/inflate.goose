// Modified from SorinS/goose-compress (Apache-2.0), see THIRD_PARTY.md.
// Fixed-space streaming reader. Share RFC tables and enforce CINFO.
namespace codecdf;

import std;
import binary;
import codecs.support;

let STREAM_END: i64 = 1;
let ERR_DATA: i64 = -2;
let INFLATE_WINDOW: i64 = 32768;

// Decoder states.
let IS_BLOCK: u8 = 0;        // at a block's 3-bit header
let IS_STORED_LEN: u8 = 1;   // at a stored block's LEN and NLEN
let IS_STORED: u8 = 2;       // copying a stored block
let IS_TABLE: u8 = 3;        // at a dynamic block's HLIT, HDIST, HCLEN
let IS_LENLENS: u8 = 4;      // reading the code length code's lengths
let IS_CODELENS: u8 = 5;     // reading the literal/length and distance code lengths
let IS_LEN: u8 = 6;          // at a literal/length symbol
let IS_LENEXT: u8 = 7;       // at a length's extra bits
let IS_DIST: u8 = 8;         // at a distance symbol
let IS_DISTEXT: u8 = 9;      // at a distance's extra bits
let IS_MATCH: u8 = 10;       // copying a match
let IS_DONE: u8 = 11;        // the last block ended
let IS_FAILED: u8 = 12;

// Two-level Huffman lookup table:
// Primary table has 512 entries (9-bit root):
//   0                       => invalid code
//   bit 31 == 1             => subtable: (1<<31) | (sub_base << 8) | sub_mask
//   bit 31 == 0             => direct entry (same packed layout as subtable u32):
//     mode 0 (codelens):  (sym << 8) | len
//     mode 1 (lit/len):
//       literal (0..255): (sym << 8) | len                  (bits 30..29 == 00)
//       invalid (286..):  (1<<29) | (sym << 8) | len        (bits 30..29 == 01)
//       EOB (256):        (1<<30) | len                     (bits 30..29 == 10)
//       length (257..285):(3<<29) | ((sym-257)<<17) | (base<<8) | (extra<<4) | len
//     mode 2 (dist):
//       valid (0..29):    (sym<<23) | (base<<8) | (extra<<4) | len
//       invalid (30..):   (1<<29) | (30<<23) | len
let HUFF_ROOT_BITS: i64 = 9;
let HUFF_ROOT_SIZE: i64 = 512;
let HUFF_ROOT_MASK: u64 = 511;
let HUFF_SUB_CAP: i64 = 384;
let HUFF_SUB_BIT: u32 = 0x80000000;
let HUFF_KIND_MASK: u32 = 0xE0000000;
let HUFF_BAD_SYM: u32 = 0x20000000;
let HUFF_EOB_BIT: u32 = 0x40000000;
let HUFF_LEN_BITS: u32 = 0x60000000;

let INF_ZERO_U8: u8[32768] = [0; 32768];
let INF_ZERO_U32: u32[512] = [0; 512];
let INF_ZERO_I16: i16[288] = [0; 288];
let INF_RLE_PERIOD: u8[16] = [0, 16, 16, 18, 16, 20, 18, 21, 16, 18, 20, 22, 24, 26, 28, 30];

struct HuffCode {
    count: i16[16],
    symbol: i16[..288] = [],
    table: u32[..512] = [],
    sub: u32[..384] = [],
    min: i64,                   // the bits a symbol is decoded from at least (see IS_LEN)
    root_bits: i64 = 9,
    root_mask: u64 = 511,
}

inline fn huff_code() -> HuffCode { HuffCode { count: [0; 16], min: 0, .. } }

inline fn huff_pack(sym: i64, l: i64, mode: i64) -> u32 {
    if mode == 1 {
        if sym < 256 { return ((sym << 8) | l) as! u32; }
        if sym == 256 { return HUFF_EOB_BIT | (l as! u32); }
        if sym < 286 {
            let idx = sym - 257;
            let base = LEN_BASE[idx] as i64;
            let ex = LEN_EXTRA[idx] as i64;
            return HUFF_LEN_BITS | ((idx as! u32) << 17) | ((base as! u32) << 8) | ((ex as! u32) << 4) | (l as! u32);
        }
        return HUFF_BAD_SYM | ((sym as! u32) << 8) | (l as! u32);
    }
    if mode == 2 {
        if sym < 30 {
            let base = DIST_BASE[sym] as i64;
            let ex = DIST_EXTRA[sym] as i64;
            return ((sym as! u32) << 23) | ((base as! u32) << 8) | ((ex as! u32) << 4) | (l as! u32);
        }
        return HUFF_BAD_SYM | (30 << 23) | (l as! u32);
    }
    return ((sym << 8) | l) as! u32;
}

struct Inflate {
    max_distance: i64 = 32768,
    state: u8,
    last: bool,                  // the block being decoded is the last
    bitbuf: u64,                 // bits taken from the input and not used, LSB first
    bitcnt: i64,
    stored_left: i64,
    nlen: i64, ndist: i64, ncode: i64, have: i64,     // a dynamic block's header
    rep_sym: i64,                // a code length repeat waiting for its extra bits
    lengths: u8[320],
    lencode: HuffCode, distcode: HuffCode,
    fixed_dist: bool,            // a fixed block: distances are 5 plain bits
    length: i64, extra: i64,     // the match being decoded (length, then distance)
    dist: i64,
    // The window: decoded bytes are written at wpos and handed out from
    // rpos; full once the window has wrapped (all 32 KiB is history).
    wpos: i64, rpos: i64, full: bool,
    window: u8[..32768] = [],
    err: i64,
    total_in: i64,               // input bytes taken, over the stream
    total_out: i64,              // bytes handed out
}

inline fn inf_ensure_window(d: Inflate&) {
    if d.window.len == 0 { d.window.append(INF_ZERO_U8); }
}

inline fn inflate_reader() -> Inflate {
    return Inflate { max_distance: 32768, state: IS_BLOCK, .. };
}

// Builds a canonical Huffman code with a dynamically sized <=9-bit primary
// table (`1 << min(9, maxlen)`) and variable-width second-level subtables so
// small trees (code lengths, distances, short blocks) touch only 2..128 slots.
fn huff_build(h: HuffCode&, lengths: const u8[:], mode: i64 = 0) -> bool {
    if h.table.len == 0 { h.table.append(INF_ZERO_U32); }
    for k in 16 { h.count[k] = 0; }
    for l in lengths { h.count[l]++; }
    h.count[0] = 0;
    var maxlen: i64 = 0;
    h.min = 0;
    for len in 1..16 {
        if h.count[len] != 0 {
            maxlen = len;
            if h.min == 0 { h.min = len; }
        }
    }
    if maxlen == 0 {
        h.root_bits = 1;
        h.root_mask = 1;
        h.table[0] = 0;
        h.table[1] = 0;
        return true;
    }
    var code: i64 = 0;
    var next: i64[16] = [0; 16];
    for len in 1..16 {
        code = (code + h.count[len - 1]) << 1;
        next[len] = code;
    }
    var left: i64 = 1;
    for len in 1..16 {
        left <<= 1;
        left -= h.count[len];
        if left < 0 { return false; }
    }
    if left != 0 && !(maxlen == 1 && h.count[1] == 1) { return false; }
    let root_bits = if maxlen <= HUFF_ROOT_BITS { maxlen } else { HUFF_ROOT_BITS };
    let root_size = 1 << root_bits;
    h.root_bits = root_bits;
    h.root_mask = (root_size - 1) as! u64;
    if left != 0 {
        h.table[0] = 0;
        h.table[1] = 0;
    }
    let has_long = maxlen > HUFF_ROOT_BITS;
    var offs: i64[16] = [0; 16];
    if has_long {
        if h.symbol.len == 0 { h.symbol.append(INF_ZERO_I16); }
        for len in 1..15 { offs[len + 1] = offs[len] + h.count[len]; }
    }
    var long_syms: u16[..288] = [];
    var long_codes: u16[..288] = [];
    var long_lens: u8[..288] = [];
    for sym in lengths.len {
        let l = lengths[sym] as i64;
        if l != 0 {
            if has_long {
                h.symbol[offs[l]] = sym as! i16;
                offs[l]++;
            }
            let c = next[l];
            next[l]++;
            if l <= root_bits {
                let r = reverse_bits(c, l);
                let entry = huff_pack(sym, l, mode);
                let step = 1 << l;
                var k = r;
                while k < root_size {
                    h.table[k] = entry;
                    k += step;
                }
            } else {
                long_syms.push(sym as! u16);
                long_codes.push(c as! u16);
                long_lens.push(l as! u8);
            }
        }
    }
    let nlong = long_syms.len;
    if nlong > 0 {
        if h.sub.len == 0 { h.sub.append(INF_ZERO_U32[..HUFF_SUB_CAP]); }
        var sub_max: u8[512] = [0; 512];
        for i in nlong {
            let c = long_codes[i] as i64;
            let l = long_lens[i] as i64;
            let pfx = reverse_bits(c >> (l - HUFF_ROOT_BITS), HUFF_ROOT_BITS);
            let extra = (l - HUFF_ROOT_BITS) as! u8;
            if extra > sub_max[pfx] { sub_max[pfx] = extra; }
        }
        var sub_pos: i64 = 0;
        for pfx in HUFF_ROOT_SIZE {
            let sb = sub_max[pfx] as i64;
            if sb != 0 {
                let ssize = 1 << sb;
                if sub_pos + ssize > HUFF_SUB_CAP { return false; }
                h.table[pfx] = HUFF_SUB_BIT | ((sub_pos as! u32) << 8) | ((ssize - 1) as! u32);
                for k in ssize { h.sub[sub_pos + k] = 0; }
                sub_pos += ssize;
            }
        }
        for i in nlong {
            let sym = long_syms[i] as i64;
            let c = long_codes[i] as i64;
            let l = long_lens[i] as i64;
            let pfx = reverse_bits(c >> (l - HUFF_ROOT_BITS), HUFF_ROOT_BITS);
            let te = h.table[pfx];
            let sub_base = ((te >> 8) & 0x7fff) as i64;
            let ssize = ((te & 127) as i64) + 1;
            let sl = l - HUFF_ROOT_BITS;
            let rem = reverse_bits(c & ((1 << sl) - 1), sl);
            let entry = huff_pack(sym, l, mode);
            let step = 1 << sl;
            var k = rem;
            while k < ssize {
                h.sub[sub_base + k] = entry;
                k += step;
            }
        }
    }
    return true;
}

// Decodes a code longer than 9 bits from bits (LSB first, n of them
// valid) when input is near EOF and cannot fill a full subtable index.
fn huff_slow(h: const HuffCode&, bits: u64, n: i64) -> i64, i64 {
    var code: i64 = 0;
    var first: i64 = 0;
    var index: i64 = 0;
    for len in 1..16 {
        if len > n { return -1, 0; }
        code |= ((bits >> (len - 1)) & 1) as i64;
        let count = h.count[len] as i64;
        if code - count < first { return h.symbol[index + (code - first)], len; }
        index += count;
        first += count;
        first <<= 1;
        code <<= 1;
    }
    return -2, 0;
}

// --- Input -----------------------------------------------------------------

// The fixed codes (RFC 1951 §3.2.6), built once.
fn fixed_lit_code() -> HuffCode {
    var h = huff_code();
    var l: u8[288] = [0; 288];
    for k in 144 { l[k] = 8; }
    for k in 144..256 { l[k] = 9; }
    for k in 256..280 { l[k] = 7; }
    for k in 280..288 { l[k] = 8; }
    huff_build(h, l, 1);
    return h;
}

let FIXED_LIT: HuffCode = fixed_lit_code();

// --- Decoding --------------------------------------------------------------

// The history a distance may reach back into.
inline fn inflate_history(d: const Inflate&) -> i64 { min(d.max_distance, if d.full { INFLATE_WINDOW } else { d.wpos }) }

// Top-level direct-to-output fast inflate loop: writes directly into caller's
// `out[op..]` when `d.rpos == d.wpos` all the way to `out.len`, eliminating
// the 32 KiB d.window double-copy and trailing-16-byte slow-path fallback.
fn inflate_fast_out(d: Inflate&, input: const u8[:], ip: i64&, bitbuf: u64&, bitcnt: i64&, h: const HuffCode&, out: u8[:], op: i64&) -> bool {
    let fixed = d.fixed_dist;
    let max_dist = d.max_distance;
    let is_full = d.full;
    let n_in = input.len;
    let dlen = out.len;
    let in_limit = n_in - 8;
    let start_op = op;
    let wpos0 = d.wpos;
    let ltab = h.table[..512];
    let lmask = h.root_mask & 511;
    let lsub = if h.sub.len == HUFF_SUB_CAP { h.sub[..384] } else { INF_ZERO_U32[..384] };
    let dtab = if fixed { FIXED_LIT.table[..512] } else { d.distcode.table[..512] };
    let dmask = if fixed { 511 as u64 } else { d.distcode.root_mask & 511 };
    let dsub = if fixed || d.distcode.sub.len != HUFF_SUB_CAP { INF_ZERO_U32[..384] } else { d.distcode.sub[..384] };
    assert(ltab.len == 512 && lsub.len == 384 && dtab.len == 512 && dsub.len == 384);
    var p = ip;
    var bb = bitbuf;
    var bc = bitcnt;
    if bc == 0 { bb = 0; }
    else if bc < 64 { bb &= ((1 as u64) << (bc as u64)) - 1; }
    var cur_op = start_op;
    var ok = true;

    while cur_op < dlen {
        if bc < 48 {
            if p <= in_limit {
                bb |= binary::u64le(input, p) << (bc as u64);
                p += (63 - bc) >> 3;
                bc |= 56;
            } else {
                while bc <= 56 && p < n_in {
                    bb |= (input[p] as u64) << (bc as u64);
                    p += 1;
                    bc += 8;
                }
                if bc < 15 && p >= n_in { break; }
            }
        }
        var e = ltab[(bb & lmask) as i64];
        if (e & HUFF_KIND_MASK) == 0 {
            if e == 0 { ok = false; break; }
            let l0 = (e & 15) as i64;
            bb >>= (l0 as u64);
            bc -= l0;
            out[cur_op] = (e >> 8) as! u8;
            cur_op += 1;
            if cur_op >= dlen || bc < 15 { continue; }
            e = ltab[(bb & lmask) as i64];
            if (e & HUFF_KIND_MASK) == 0 {
                if e == 0 { ok = false; break; }
                let l1 = (e & 15) as i64;
                bb >>= (l1 as u64);
                bc -= l1;
                out[cur_op] = (e >> 8) as! u8;
                cur_op += 1;
                if cur_op >= dlen || bc < 15 { continue; }
                e = ltab[(bb & lmask) as i64];
                if (e & HUFF_KIND_MASK) == 0 {
                    if e == 0 { ok = false; break; }
                    let l2 = (e & 15) as i64;
                    bb >>= (l2 as u64);
                    bc -= l2;
                    out[cur_op] = (e >> 8) as! u8;
                    cur_op += 1;
                    if cur_op >= dlen || bc < 15 { continue; }
                    e = ltab[(bb & lmask) as i64];
                    if (e & HUFF_KIND_MASK) == 0 {
                        if e == 0 { ok = false; break; }
                        let l3 = (e & 15) as i64;
                        bb >>= (l3 as u64);
                        bc -= l3;
                        out[cur_op] = (e >> 8) as! u8;
                        cur_op += 1;
                        continue;
                    }
                    if bc < 20 { continue; }
                }
                if bc < 20 { continue; }
            }
        }
        if (e & HUFF_SUB_BIT) != 0 {
            e = lsub[(((e >> 8) & 0x7fff) as i64) + (((bb >> 9) & ((e & 127) as u64)) as i64)];
            if e == 0 { ok = false; break; }
            if (e & HUFF_KIND_MASK) == 0 {
                let l = (e & 15) as i64;
                if l > bc { break; }
                bb >>= (l as u64);
                bc -= l;
                out[cur_op] = (e >> 8) as! u8;
                cur_op += 1;
                continue;
            }
        }
        let kind = e & HUFF_LEN_BITS;
        let len = (e & 15) as i64;
        if kind == HUFF_EOB_BIT {
            if len > bc { break; }
            bb >>= (len as u64);
            bc -= len;
            d.state = IS_BLOCK;
            break;
        }
        if kind != HUFF_LEN_BITS { ok = false; break; }
        let le = ((e >> 4) & 15) as i64;
        if bc < len + le + 28 {
            if p <= in_limit {
                bb |= binary::u64le(input, p) << (bc as u64);
                p += (63 - bc) >> 3;
                bc |= 56;
            } else {
                while bc <= 56 && p < n_in {
                    bb |= (input[p] as u64) << (bc as u64);
                    p += 1;
                    bc += 8;
                }
                if bc < len + le + 28 && p >= n_in { break; }
            }
        }
        bb >>= (len as u64);
        bc -= len;
        var length = ((e >> 8) & 511) as i64;
        if le != 0 {
            length += (bb & (((1 as u64) << (le as u64)) - 1)) as! i64;
            bb >>= (le as u64);
            bc -= le;
        }
        var dist: i64 = 0;
        if fixed {
            let dsym = REV5[(bb & 31) as i64] as i64;
            bb >>= 5;
            bc -= 5;
            if dsym >= 30 { ok = false; break; }
            let xe = DIST_EXTRA[dsym] as i64;
            dist = (DIST_BASE[dsym] as i64) + (if xe != 0 {
                let v = (bb & (((1 as u64) << (xe as u64)) - 1)) as! i64;
                bb >>= (xe as u64);
                bc -= xe;
                v
            } else { 0 });
        } else {
            var de = dtab[(bb & dmask) as i64];
            if (de & HUFF_SUB_BIT) != 0 {
                de = dsub[(((de >> 8) & 0x7fff) as i64) + (((bb >> 9) & ((de & 127) as u64)) as i64)];
            }
            if de == 0 || (de & HUFF_BAD_SYM) != 0 { ok = false; break; }
            let dlen_b = (de & 15) as i64;
            bb >>= (dlen_b as u64);
            bc -= dlen_b;
            let xe = ((de >> 4) & 15) as i64;
            dist = ((de >> 8) & 0x7fff) as i64;
            if xe != 0 {
                dist += (bb & (((1 as u64) << (xe as u64)) - 1)) as! i64;
                bb >>= (xe as u64);
                bc -= xe;
            }
        }
        let wrote_now = cur_op - start_op;
        let avail = min(max_dist, if is_full { INFLATE_WINDOW } else { wpos0 + wrote_now });
        if dist > avail { ok = false; break; }
        let take_len = min(length, dlen - cur_op);
        if dist <= wrote_now {
            if dist >= take_len {
                let src = cur_op - dist;
                if take_len == 8 {
                    out[cur_op..cur_op + 8].move_from(out[src..src + 8]);
                } else if take_len > 8 && take_len <= 16 {
                    out[cur_op..cur_op + 8].move_from(out[src..src + 8]);
                    out[cur_op + take_len - 8..cur_op + take_len].move_from(out[src + take_len - 8..src + take_len]);
                } else if take_len == 4 {
                    out[cur_op..cur_op + 4].move_from(out[src..src + 4]);
                } else if take_len > 4 && take_len < 8 {
                    out[cur_op..cur_op + 4].move_from(out[src..src + 4]);
                    out[cur_op + take_len - 4..cur_op + take_len].move_from(out[src + take_len - 4..src + take_len]);
                } else if take_len < 4 {
                    var k: i64 = 0;
                    while k < take_len { out[cur_op + k] = out[src + k]; k += 1; }
                } else if take_len <= 32 {
                    out[cur_op..cur_op + 16].move_from(out[src..src + 16]);
                    out[cur_op + take_len - 16..cur_op + take_len].move_from(out[src + take_len - 16..src + take_len]);
                } else {
                    out[cur_op..cur_op + take_len].move_from(out[src..src + take_len]);
                }
            } else if dist == 1 {
                let b = out[cur_op - 1];
                if take_len <= 16 {
                    var k: i64 = 0;
                    while k < take_len { out[cur_op + k] = b; k += 1; }
                } else {
                    out[cur_op] = b; out[cur_op + 1] = b; out[cur_op + 2] = b; out[cur_op + 3] = b;
                    out[cur_op + 4] = b; out[cur_op + 5] = b; out[cur_op + 6] = b; out[cur_op + 7] = b;
                    out[cur_op + 8..cur_op + 16].move_from(out[cur_op..cur_op + 8]);
                    var have: i64 = 16;
                    if take_len >= 32 {
                        out[cur_op + 16..cur_op + 32].move_from(out[cur_op..cur_op + 16]);
                        have = 32;
                        while have + 32 <= take_len {
                            out[cur_op + have..cur_op + have + 32].move_from(out[cur_op..cur_op + 32]);
                            have += 32;
                        }
                    }
                    if have < take_len {
                        let rem = take_len - have;
                        if rem <= 16 {
                            out[cur_op + take_len - 16..cur_op + take_len].move_from(out[cur_op..cur_op + 16]);
                        } else {
                            out[cur_op + take_len - 32..cur_op + take_len].move_from(out[cur_op..cur_op + 32]);
                        }
                    }
                }
            } else if dist == 3 && take_len >= 24 {
                let b0 = out[cur_op - 3];
                let b1 = out[cur_op - 2];
                let b2 = out[cur_op - 1];
                out[cur_op] = b0; out[cur_op + 1] = b1; out[cur_op + 2] = b2;
                out[cur_op + 3] = b0; out[cur_op + 4] = b1; out[cur_op + 5] = b2;
                out[cur_op + 6] = b0; out[cur_op + 7] = b1; out[cur_op + 8] = b2;
                out[cur_op + 9] = b0; out[cur_op + 10] = b1; out[cur_op + 11] = b2;
                out[cur_op + 12..cur_op + 24].move_from(out[cur_op..cur_op + 12]);
                var have: i64 = 24;
                while have + 24 <= take_len {
                    out[cur_op + have..cur_op + have + 24].move_from(out[cur_op..cur_op + 24]);
                    have += 24;
                }
                if have < take_len {
                    out[cur_op + have..cur_op + take_len].move_from(out[cur_op..cur_op + (take_len - have)]);
                }
            } else if dist < 16 {
                let period = INF_RLE_PERIOD[dist] as i64;
                let seed = min(take_len, period);
                var k: i64 = 0;
                while k < seed { out[cur_op + k] = out[cur_op + k - dist]; k += 1; }
                var have = seed;
                while have < take_len {
                    let step = min(have, take_len - have);
                    out[cur_op + have..cur_op + have + step].move_from(out[cur_op..cur_op + step]);
                    have += step;
                }
            } else {
                out[cur_op..cur_op + dist].move_from(out[cur_op - dist..cur_op]);
                var have = dist;
                while have < take_len {
                    let step = min(have, take_len - have);
                    out[cur_op + have..cur_op + have + step].move_from(out[cur_op..cur_op + step]);
                    have += step;
                }
            }
        } else {
            inf_ensure_window(d);
            let hist_dist = dist - wrote_now;
            let from_hist = min(take_len, hist_dist);
            var hsrc = wpos0 - hist_dist;
            if hsrc < 0 { hsrc += INFLATE_WINDOW; }
            let htail = INFLATE_WINDOW - hsrc;
            if htail >= from_hist {
                out[cur_op..cur_op + from_hist].move_from(d.window[hsrc..hsrc + from_hist]);
            } else {
                out[cur_op..cur_op + htail].move_from(d.window[hsrc..INFLATE_WINDOW]);
                out[cur_op + htail..cur_op + from_hist].move_from(d.window[..from_hist - htail]);
            }
            var have = from_hist;
            var s2 = start_op;
            while have < take_len {
                let step = min(take_len - have, cur_op + have - s2);
                out[cur_op + have..cur_op + have + step].move_from(out[s2..s2 + step]);
                have += step;
                s2 += step;
            }
        }
        cur_op += take_len;
        if take_len < length {
            d.length = length - take_len;
            d.dist = dist;
            d.state = IS_MATCH;
            break;
        }
    }

    while bc >= 8 && p > 0 {
        p -= 1;
        bc -= 8;
    }
    bb &= ((1 as u64) << (bc as u64)) - 1;
    let wrote = cur_op - start_op;
    // Retain trailing 32 KiB in d.window unless the final block just ended.
    if wrote > 0 && !(d.last && d.state == IS_BLOCK) {
        if wrote >= INFLATE_WINDOW {
            if d.window.len == 0 {
                d.window.append(out[cur_op - INFLATE_WINDOW..cur_op]);
            } else {
                d.window[..INFLATE_WINDOW].move_from(out[cur_op - INFLATE_WINDOW..cur_op]);
            }
            d.wpos = 0;
            d.rpos = 0;
            d.full = true;
        } else {
            inf_ensure_window(d);
            let first = min(wrote, INFLATE_WINDOW - wpos0);
            d.window[wpos0..wpos0 + first].move_from(out[start_op..start_op + first]);
            if first < wrote {
                let rem = wrote - first;
                d.window[..rem].move_from(out[start_op + first..cur_op]);
                d.wpos = rem;
                d.rpos = rem;
                d.full = true;
            } else {
                let nw = wpos0 + first;
                if nw == INFLATE_WINDOW {
                    d.wpos = 0;
                    d.rpos = 0;
                    d.full = true;
                } else {
                    d.wpos = nw;
                    d.rpos = nw;
                }
            }
        }
    }
    op = cur_op;
    ip = p;
    bitbuf = bb;
    bitcnt = bc;
    return ok;
}

// Top-level fast inflate loop: all bitbuffer/cursor variables live in CPU registers.
// Uses 9-bit 2-level LUT + 64-bit branchless refill + 2x literal fast path.
fn inflate_fast(d: Inflate&, input: const u8[:], ip: i64&, bitbuf: u64&, bitcnt: i64&, h: const HuffCode&) -> bool {
    inf_ensure_window(d);
    let fixed = d.fixed_dist;
    let max_dist = d.max_distance;
    let is_full = d.full;
    let n_in = input.len;
    let wlimit = INFLATE_WINDOW - 258;
    let in_limit = n_in - 16;
    var p = ip;
    var bb = bitbuf;
    var bc = bitcnt;
    if bc == 0 { bb = 0; }
    else if bc < 64 { bb &= ((1 as u64) << (bc as u64)) - 1; }
    var wpos = d.wpos;
    var ok = true;

    let lmask = h.root_mask & 511;
    let dmask = if fixed { 511 as u64 } else { d.distcode.root_mask & 511 };
    while p <= in_limit && wpos <= wlimit {
        if bc < 32 {
            bb |= binary::u64le(input, p) << (bc as u64);
            p += (63 - bc) >> 3;
            bc |= 56;
        }
        var e = h.table[(bb & lmask) as i64];
        // Fast literal run: decode up to 3 direct literals without refilling,
        // and fall straight into match/EOB decoding if a non-literal appears.
        if (e & HUFF_KIND_MASK) == 0 {
            if e == 0 { ok = false; break; }
            let l0 = (e & 15) as i64;
            bb >>= (l0 as u64);
            bc -= l0;
            d.window[wpos] = (e >> 8) as! u8;
            wpos += 1;
            if wpos > wlimit { continue; }
            e = h.table[(bb & lmask) as i64];
            if (e & HUFF_KIND_MASK) == 0 {
                if e == 0 { ok = false; break; }
                let l1 = (e & 15) as i64;
                bb >>= (l1 as u64);
                bc -= l1;
                d.window[wpos] = (e >> 8) as! u8;
                wpos += 1;
                if wpos > wlimit || bc < 20 { continue; }
                e = h.table[(bb & lmask) as i64];
                if (e & HUFF_KIND_MASK) == 0 {
                    if e == 0 { ok = false; break; }
                    let l2 = (e & 15) as i64;
                    bb >>= (l2 as u64);
                    bc -= l2;
                    d.window[wpos] = (e >> 8) as! u8;
                    wpos += 1;
                    continue;
                }
                if bc < 20 { continue; }
            }
        }
        if (e & HUFF_SUB_BIT) != 0 {
            e = h.sub[(((e >> 8) & 0x7fff) as i64) + (((bb >> 9) & ((e & 127) as u64)) as i64)];
            if e == 0 { ok = false; break; }
            if (e & HUFF_KIND_MASK) == 0 {
                let l = (e & 15) as i64;
                bb >>= (l as u64);
                bc -= l;
                d.window[wpos] = (e >> 8) as! u8;
                wpos += 1;
                continue;
            }
        }
        let kind = e & HUFF_LEN_BITS;
        let len = (e & 15) as i64;
        bb >>= (len as u64);
        bc -= len;
        if kind == HUFF_EOB_BIT {
            d.state = IS_BLOCK;
            break;
        }
        if kind != HUFF_LEN_BITS { ok = false; break; }
        var length = ((e >> 8) & 511) as i64;
        let le = ((e >> 4) & 15) as i64;
        if le != 0 {
            length += (bb & (((1 as u64) << (le as u64)) - 1)) as! i64;
            bb >>= (le as u64);
            bc -= le;
        }
        if bc < 30 {
            bb |= binary::u64le(input, p) << (bc as u64);
            p += (63 - bc) >> 3;
            bc |= 56;
        }
        var dist: i64 = 0;
        if fixed {
            let dsym = REV5[(bb & 31) as i64] as i64;
            bb >>= 5;
            bc -= 5;
            if dsym >= 30 { ok = false; break; }
            let xe = DIST_EXTRA[dsym] as i64;
            dist = (DIST_BASE[dsym] as i64) + (if xe != 0 {
                let v = (bb & (((1 as u64) << (xe as u64)) - 1)) as! i64;
                bb >>= (xe as u64);
                bc -= xe;
                v
            } else { 0 });
        } else {
            var de = d.distcode.table[(bb & dmask) as i64];
            if (de & HUFF_SUB_BIT) != 0 {
                de = d.distcode.sub[(((de >> 8) & 0x7fff) as i64) + (((bb >> 9) & ((de & 127) as u64)) as i64)];
            }
            if de == 0 || (de & HUFF_BAD_SYM) != 0 { ok = false; break; }
            let dlen = (de & 15) as i64;
            bb >>= (dlen as u64);
            bc -= dlen;
            let xe = ((de >> 4) & 15) as i64;
            dist = ((de >> 8) & 0x7fff) as i64;
            if xe != 0 {
                dist += (bb & (((1 as u64) << (xe as u64)) - 1)) as! i64;
                bb >>= (xe as u64);
                bc -= xe;
            }
        }
        let avail = min(max_dist, if is_full { INFLATE_WINDOW } else { wpos });
        if dist > avail { ok = false; break; }
        if wpos >= dist {
            if dist >= length {
                let src = wpos - dist;
                if length == 8 {
                    d.window[wpos..wpos + 8].move_from(d.window[src..src + 8]);
                } else if length < 8 {
                    var k: i64 = 0;
                    while k < length { d.window[wpos + k] = d.window[src + k]; k += 1; }
                } else {
                    d.window[wpos..wpos + length].move_from(d.window[src..src + length]);
                }
            } else if dist == 1 {
                let b = d.window[wpos - 1];
                let seed = min(length, 16);
                var k: i64 = 0;
                while k < seed { d.window[wpos + k] = b; k += 1; }
                var have = seed;
                while have < length {
                    let step = min(have, length - have);
                    d.window[wpos + have..wpos + have + step].move_from(d.window[wpos..wpos + step]);
                    have += step;
                }
            } else {
                d.window[wpos..wpos + dist].move_from(d.window[wpos - dist..wpos]);
                var have = dist;
                while have < length {
                    let step = min(have, length - have);
                    d.window[wpos + have..wpos + have + step].move_from(d.window[wpos..wpos + step]);
                    have += step;
                }
            }
        } else {
            let src = wpos - dist + INFLATE_WINDOW;
            let tail = INFLATE_WINDOW - src;
            if tail >= length {
                d.window[wpos..wpos + length].move_from(d.window[src..src + length]);
            } else {
                d.window[wpos..wpos + tail].move_from(d.window[src..INFLATE_WINDOW]);
                var have = tail;
                var s2: i64 = 0;
                while have < length {
                    let step = min(length - have, wpos + have - s2);
                    d.window[wpos + have..wpos + have + step].move_from(d.window[s2..s2 + step]);
                    have += step;
                    s2 += step;
                }
            }
        }
        wpos += length;
    }

    while bc >= 8 && p > 0 {
        p -= 1;
        bc -= 8;
    }
    bb &= ((1 as u64) << (bc as u64)) - 1;
    d.wpos = wpos;
    ip = p;
    bitbuf = bb;
    bitcnt = bc;
    return ok;
}

// Decodes what of `input` it can, writing at most out.len bytes into out:
// the input bytes it took, the bytes it wrote, and 0 (needs more input or
// room), STREAM_END (the stream ended and everything is written), or an
// error. Input after the stream's end is not taken.
fn inflate_read(d: Inflate&, input: const u8[:], out: u8[:]) -> i64, i64, i64 {
    var ip: i64 = 0;
    var op: i64 = 0;
    let n_in = input.len;
    var bitbuf = d.bitbuf;
    var bitcnt = d.bitcnt;
    var st: i64 = 0;
    // Hands out what the window holds, then makes room in it.
    fn drain() {
        let n = min(d.wpos - d.rpos, out.len - op);
        if n > 0 {
            out[op..op + n].move_from(d.window[d.rpos..d.rpos + n]);
            op += n;
            d.rpos += n;
        }
        if d.rpos == INFLATE_WINDOW {
            d.wpos = 0;
            d.rpos = 0;
            d.full = true;
        }
    }
    fn need(n: i64) -> bool {
        while bitcnt < n {
            if ip >= n_in { return false; }
            bitbuf |= (input[ip] as u64) << bitcnt;
            ip++;
            bitcnt += 8;
        }
        return true;
    }
    fn take(n: i64) -> i64 {
        let v = (bitbuf & ((1 << n) - 1)) as! i64;
        bitbuf >>= n;
        bitcnt -= n;
        return v;
    }
    // A symbol of h: >= 0, -1 for more input, -2 for an invalid code.
    fn decode(h: const HuffCode&, mode: i64 = 0) -> i64 {
        let mask = h.root_mask & 511;
        loop {
            let e = h.table[(bitbuf & mask) as i64];
            if e == 0 {
                if bitcnt >= 1 { return -2; }
            } else if (e & HUFF_SUB_BIT) == 0 {
                let len = (e & 15) as i64;
                if len <= bitcnt {
                    bitbuf >>= len;
                    bitcnt -= len;
                    if mode == 0 { return (e >> 8) as i64; }
                    if mode == 2 { return ((e >> 23) & 31) as i64; }
                    let kind = e & HUFF_LEN_BITS;
                    if kind == 0 { return ((e >> 8) & 255) as i64; }
                    if kind == HUFF_EOB_BIT { return 256; }
                    if kind == HUFF_LEN_BITS { return 257 + (((e >> 17) & 31) as i64); }
                    return ((e >> 8) & 511) as i64;
                }
            } else if bitcnt >= HUFF_ROOT_BITS + 1 {
                let sym, slen = huff_slow(h, bitbuf, bitcnt);
                if sym >= 0 {
                    bitbuf >>= slen;
                    bitcnt -= slen;
                    return sym;
                }
                if sym == -2 || bitcnt >= 15 { return -2; }
            }
            if ip >= n_in { return -1; }
            bitbuf |= (input[ip] as u64) << bitcnt;
            ip++;
            bitcnt += 8;
        }
        return -1;
    }
    fn fail(e: i64) {
        d.err = e;
        d.state = IS_FAILED;
        st = e;
    }

    if d.err != 0 {
        drain();
        d.total_out += op;
        return 0, op, if d.rpos < d.wpos { 0 } else { d.err };
    }
    loop {
        let s = d.state;
        if s == IS_BLOCK {
            if d.last {
                d.state = IS_DONE;
                continue;
            }
            if !need(3) { break; }
            d.last = take(1) == 1;
            let typ = take(2);
            if typ == 0 {
                d.state = IS_STORED_LEN;
            } else if typ == 1 {
                d.fixed_dist = true;
                d.state = IS_LEN;
            } else if typ == 2 {
                d.fixed_dist = false;
                d.state = IS_TABLE;
            } else {
                fail(ERR_DATA);
                break;
            }
        } else if s == IS_STORED_LEN {
            take(bitcnt & 7);
            if !need(32) { break; }
            let len = take(16);
            let nlen = take(16);
            if len != (nlen ^ 0xffff) { fail(ERR_DATA); break; }
            d.stored_left = len;
            d.state = IS_STORED;
        } else if s == IS_STORED {
            if d.stored_left == 0 {
                d.state = IS_BLOCK;
                continue;
            }
            // Fast direct bypass for byte-aligned stored blocks: copy straight
            // from input to out and keep only the trailing 32 KiB in window.
            if bitcnt == 0 && d.rpos == d.wpos && op < out.len && ip < n_in {
                let n = min(d.stored_left, min(out.len - op, n_in - ip));
                out[op..op + n].move_from(input[ip..ip + n]);
                if !d.last {
                    if n >= INFLATE_WINDOW {
                        if d.window.len == 0 {
                            d.window.append(input[ip + n - INFLATE_WINDOW..ip + n]);
                        } else {
                            d.window[..INFLATE_WINDOW].move_from(input[ip + n - INFLATE_WINDOW..ip + n]);
                        }
                        d.wpos = 0;
                        d.rpos = 0;
                        d.full = true;
                    } else {
                        inf_ensure_window(d);
                        let first = min(n, INFLATE_WINDOW - d.wpos);
                        d.window[d.wpos..d.wpos + first].move_from(input[ip..ip + first]);
                        if first < n {
                            let rem = n - first;
                            d.window[..rem].move_from(input[ip + first..ip + n]);
                            d.wpos = rem;
                            d.rpos = rem;
                            d.full = true;
                        } else {
                            d.wpos += first;
                            if d.wpos == INFLATE_WINDOW {
                                d.wpos = 0;
                                d.rpos = 0;
                                d.full = true;
                            } else {
                                d.rpos = d.wpos;
                            }
                        }
                    }
                }
                ip += n;
                op += n;
                d.stored_left -= n;
                continue;
            }
            if d.wpos == INFLATE_WINDOW {
                drain();
                if d.wpos == INFLATE_WINDOW { break; }
            }
            if bitcnt > 0 {
                inf_ensure_window(d);
                d.window[d.wpos] = take(8) as! u8;
                d.wpos++;
                d.stored_left--;
                continue;
            }
            var n = min(d.stored_left, INFLATE_WINDOW - d.wpos);
            n = min(n, n_in - ip);
            if n == 0 { break; }
            inf_ensure_window(d);
            d.window[d.wpos..d.wpos + n].move_from(input[ip..ip + n]);
            ip += n;
            d.wpos += n;
            d.stored_left -= n;
        } else if s == IS_TABLE {
            if !need(14) { break; }
            d.nlen = take(5) + 257;
            d.ndist = take(5) + 1;
            d.ncode = take(4) + 4;
            if d.nlen > 286 || d.ndist > 30 { fail(ERR_DATA); break; }
            d.have = 0;
            d.state = IS_LENLENS;
        } else if s == IS_LENLENS {
            while d.have < d.ncode {
                if !need(3) { break; }
                d.lengths[CODE_ORDER[d.have]] = take(3) as! u8;
                d.have++;
            }
            if d.have < d.ncode { break; }
            while d.have < 19 {
                d.lengths[CODE_ORDER[d.have]] = 0;
                d.have++;
            }
            if !huff_build(d.lencode, d.lengths[..19]) { fail(ERR_DATA); break; }
            d.have = 0;
            d.rep_sym = 0;
            d.state = IS_CODELENS;
        } else if s == IS_CODELENS {
            let total = d.nlen + d.ndist;
            var bad = false;
            var more = false;
            while d.have < total {
                var sym = d.rep_sym;
                if sym == 0 {
                    sym = decode(d.lencode);
                    if sym == -1 { more = true; break; }
                    if sym < 0 { bad = true; break; }
                    if sym < 16 {
                        d.lengths[d.have] = sym as! u8;
                        d.have++;
                        continue;
                    }
                    if sym == 16 && d.have == 0 { bad = true; break; }
                    d.rep_sym = sym;
                }
                let nb: i64 = if sym == 16 { 2 } else if sym == 17 { 3 } else { 7 };
                if !need(nb) { more = true; break; }
                d.rep_sym = 0;
                var rep: i64 = if sym == 18 { 11 } else { 3 };
                rep += take(nb);
                let len: u8 = if sym == 16 { d.lengths[d.have - 1] } else { 0 };
                if d.have + rep > total { bad = true; break; }
                for k in rep {
                    d.lengths[d.have] = len;
                    d.have++;
                }
            }
            if bad { fail(ERR_DATA); break; }
            if more { break; }
            if d.lengths[256] == 0 { fail(ERR_DATA); break; }
            if !huff_build(d.lencode, d.lengths[..d.nlen], 1) { fail(ERR_DATA); break; }
            d.lencode.min = max(d.lencode.min, d.lengths[256]);
            if !huff_build(d.distcode, d.lengths[d.nlen..d.nlen + d.ndist], 2) { fail(ERR_DATA); break; }
            d.state = IS_LEN;
        } else if s == IS_LEN {
            if d.rpos < d.wpos {
                drain();
                if d.rpos < d.wpos { break; }
            }
            if op < out.len && (ip + 8 <= n_in || bitcnt + (n_in - ip) * 8 >= 15) {
                let ok = if d.fixed_dist { inflate_fast_out(d, input, ip, bitbuf, bitcnt, FIXED_LIT, out, op) }
                         else { inflate_fast_out(d, input, ip, bitbuf, bitcnt, d.lencode, out, op) };
                if !ok { fail(ERR_DATA); break; }
                if op == out.len && d.state != IS_BLOCK { break; }
                if d.state == IS_BLOCK || d.state == IS_MATCH { continue; }
            }
            if d.wpos == INFLATE_WINDOW {
                drain();
                if d.wpos == INFLATE_WINDOW { break; }
            }
            if ip + 16 <= n_in && d.wpos <= INFLATE_WINDOW - 258 {
                let ok = if d.fixed_dist { inflate_fast(d, input, ip, bitbuf, bitcnt, FIXED_LIT) }
                         else { inflate_fast(d, input, ip, bitbuf, bitcnt, d.lencode) };
                if !ok { fail(ERR_DATA); break; }
                continue;
            }
            if !need(if d.fixed_dist { 7 } else { d.lencode.min }) { break; }
            let sym = if d.fixed_dist { decode(FIXED_LIT, 1) } else { decode(d.lencode, 1) };
            if sym == -1 { break; }
            if sym < 0 { fail(ERR_DATA); break; }
            if sym < 256 {
                inf_ensure_window(d);
                d.window[d.wpos] = sym as! u8;
                d.wpos++;
                continue;
            }
            if sym == 256 {
                d.state = IS_BLOCK;
                continue;
            }
            if sym >= 286 { fail(ERR_DATA); break; }
            d.length = LEN_BASE[sym - 257];
            d.extra = LEN_EXTRA[sym - 257];
            d.state = IS_LENEXT;
        } else if s == IS_LENEXT {
            if !need(d.extra) { break; }
            d.length += take(d.extra);
            d.state = IS_DIST;
        } else if s == IS_DIST {
            var sym: i64 = 0;
            if d.fixed_dist {
                if !need(5) { break; }
                sym = REV5[take(5)] as i64;
            } else {
                sym = decode(d.distcode, 2);
                if sym == -1 { break; }
                if sym < 0 { fail(ERR_DATA); break; }
            }
            if sym >= 30 { fail(ERR_DATA); break; }
            d.dist = DIST_BASE[sym];
            d.extra = DIST_EXTRA[sym];
            d.state = IS_DISTEXT;
        } else if s == IS_DISTEXT {
            if !need(d.extra) { break; }
            d.dist += take(d.extra);
            if d.dist > inflate_history(d) { fail(ERR_DATA); break; }
            d.state = IS_MATCH;
        } else if s == IS_MATCH {
            inf_ensure_window(d);
            if d.rpos == d.wpos && op < out.len {
                let take_len = min(d.length, out.len - op);
                let dist = d.dist;
                let wpos0 = d.wpos;
                let from_hist = min(take_len, dist);
                var hsrc = wpos0 - dist;
                if hsrc < 0 { hsrc += INFLATE_WINDOW; }
                let htail = INFLATE_WINDOW - hsrc;
                if htail >= from_hist {
                    out[op..op + from_hist].move_from(d.window[hsrc..hsrc + from_hist]);
                } else {
                    out[op..op + htail].move_from(d.window[hsrc..INFLATE_WINDOW]);
                    out[op + htail..op + from_hist].move_from(d.window[..from_hist - htail]);
                }
                var have = from_hist;
                var s2 = op;
                while have < take_len {
                    let step = min(take_len - have, op + have - s2);
                    out[op + have..op + have + step].move_from(out[s2..s2 + step]);
                    have += step;
                    s2 += step;
                }
                let first = min(take_len, INFLATE_WINDOW - wpos0);
                d.window[wpos0..wpos0 + first].move_from(out[op..op + first]);
                if first < take_len {
                    let rem = take_len - first;
                    d.window[..rem].move_from(out[op + first..op + take_len]);
                    d.wpos = rem;
                    d.rpos = rem;
                    d.full = true;
                } else {
                    let nw = wpos0 + first;
                    if nw == INFLATE_WINDOW {
                        d.wpos = 0;
                        d.rpos = 0;
                        d.full = true;
                    } else {
                        d.wpos = nw;
                        d.rpos = nw;
                    }
                }
                op += take_len;
                d.length -= take_len;
                if d.length == 0 { d.state = IS_LEN; }
                continue;
            }
            if d.wpos == INFLATE_WINDOW {
                drain();
                if d.wpos == INFLATE_WINDOW { break; }
            }
            let n = min(d.length, INFLATE_WINDOW - d.wpos);
            var src = d.wpos - d.dist;
            if src < 0 { src += INFLATE_WINDOW; }
            for k in n {
                d.window[d.wpos] = d.window[src];
                d.wpos++;
                src++;
                if src == INFLATE_WINDOW { src = 0; }
            }
            d.length -= n;
            if d.length == 0 { d.state = IS_LEN; }
        } else if s == IS_DONE {
            drain();
            if d.rpos == d.wpos {
                take(bitcnt & 7);
                st = STREAM_END;
            }
            break;
        } else {
            break;
        }
    }
    if st == 0 { drain(); }
    if st < 0 {
        drain();
        if d.rpos < d.wpos { st = 0; }
    }
    d.bitbuf = bitbuf;
    d.bitcnt = bitcnt;
    d.total_in += ip;
    d.total_out += op;
    return ip, op, st;
}
