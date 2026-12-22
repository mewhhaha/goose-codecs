namespace brread;

import std;
import binary;
import codecs.br.prefix;
import codecs.br.dictionary;

const WINDOW: i64 = 0;
const META: i64 = 1;
const PLAIN: i64 = 2;
const SKIP: i64 = 3;
const BLOCKS: i64 = 4;
const MODES: i64 = 5;
const MAP: i64 = 6;
const MAP_ITEM: i64 = 7;
const TREES: i64 = 8;
const COMMAND: i64 = 9;
const INSERT: i64 = 10;
const DISTANCE: i64 = 11;
const COPY: i64 = 12;
const WORD: i64 = 13;
const DONE: i64 = 14;

struct Group {
    types: i64 = 1,
    current: i64 = 0,
    previous: i64 = 1,
    left: i64 = 0,
    trees: i64 = 1,
    base: i64 = 0,
}

root struct Reader {
    wire_left: i64,
    room: i64,
    error: i64 = 0,
    bits: Input = Input {},
    phase: i64 = WINDOW,
    last: bool = false,
    remaining: i64 = 0,
    history: u8[>..] = [],
    window: i64 = 0,
    head: i64 = 0,
    prev1: u8 = 0,
    prev2: u8 = 0,
    recent: i64[4] = [4,11,15,16],
    groups: Group[3] = [Group {}; 3],
    group_trees: Tree[>..] = [],
    gi: i64 = 0,
    post: i64 = 0,
    direct: i64 = 0,
    modes: u8[256] = [0; 256],
    maps: u8[>..] = [],
    dist_map_base: i64 = 0,
    map_tree: Tree[>..] = [],
    map_at: i64 = 0,
    map_end: i64 = 0,
    rle: i64 = 0,
    trees: Tree[>..] = [],
    tree_at: i64 = 0,
    insert: i64 = 0,
    length: i64 = 0,
    implicit: bool = false,
    distance: i64 = 0,
    transformed: u8[..48] = [],
    at: i64 = 0,
}

let BLOCK_BASE: i64[26] = [1,5,9,13,17,25,33,41,49,65,81,97,113,145,177,209,
    241,305,369,497,753,1265,2289,4337,8433,16625];
let BLOCK_BITS: i64[26] = [2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,6,6,7,8,9,10,11,12,13,24];

fn block_length(b: Input&, lt: const Tree&) -> i64 {
    let id = symbol(b, lt);
    return BLOCK_BASE[id] + take(b, BLOCK_BITS[id]);
}

fn switch_block(r: Reader&, gi: i64) -> bool {
    if r.groups[gi].left != 0 { return true; }
    let code = symbol(r.bits, r.group_trees[gi * 2]);
    let count = block_length(r.bits, r.group_trees[gi * 2 + 1]);
    if r.bits.short { return false; }
    let next = if code == 0 { r.groups[gi].previous } else if code == 1 { r.groups[gi].current + 1 } else { code - 2 };
    r.groups[gi].previous = r.groups[gi].current;
    r.groups[gi].current = next % r.groups[gi].types;
    r.groups[gi].left = count;
    return true;
}

fn block_group(r: Reader&, gi: i64) -> bool {
    let types = count_code(r.bits);
    r.groups[gi].types = types;
    r.groups[gi].current = 0;
    r.groups[gi].previous = 1;
    r.groups[gi].left = 1 << 30;
    if types > 1 {
        while r.group_trees.len < 6 { r.group_trees.push(Tree {}); }
        if !tree(r.bits, r.group_trees[gi * 2], types + 2) || !tree(r.bits, r.group_trees[gi * 2 + 1], 26) { return false; }
        r.groups[gi].left = block_length(r.bits, r.group_trees[gi * 2 + 1]);
    }
    return !r.bits.short;
}

fn begin_map(r: Reader&) -> bool {
    let count = count_code(r.bits);
    let rle = if count > 1 && take(r.bits, 1) != 0 { take(r.bits, 4) + 1 } else { 0 };
    if r.bits.short { return false; }
    if count > 1 {
        if r.map_tree.len == 0 { r.map_tree.push(Tree {}); }
        if !tree(r.bits, r.map_tree[0], count + rle) { return false; }
    }
    r.rle = rle;
    r.groups[r.gi].trees = count;
    if r.gi == 0 {
        r.map_at = 0;
        r.map_end = r.groups[0].types * 64;
        r.dist_map_base = r.map_end;
        if r.maps.len < r.map_end { r.maps.resize(r.map_end, 0); }
    } else {
        r.map_at = r.dist_map_base;
        r.map_end = r.dist_map_base + r.groups[2].types * 4;
        if r.maps.len < r.map_end { r.maps.resize(r.map_end, 0); }
    }
    if count == 1 {
        for i in r.map_at..r.map_end { r.maps[i] = 0; }
        r.map_at = r.map_end;
    }
    r.phase = MAP_ITEM;
    return true;
}

fn map_item(r: Reader&) -> bool {
    if r.map_at < r.map_end {
        let sym = symbol(r.bits, r.map_tree[0]);
        let run = sym > 0 && sym <= r.rle;
        let n = if run { (1 << sym) + take(r.bits, sym) } else { 1 };
        if r.bits.short || n > r.map_end - r.map_at { return false; }
        let value = if sym > r.rle { sym - r.rle } else { 0 };
        for _ in n { r.maps[r.map_at] = value as u8; r.map_at += 1; }
        return true;
    }
    if r.groups[r.gi].trees > 1 && take(r.bits, 1) != 0 {
        var order: u8[256] = [0; 256];
        for i in 256 { order[i] = i as u8; }
        let start = if r.gi == 0 { 0 } else { r.dist_map_base };
        for i in start..r.map_end {
            var index = r.maps[i] as i64;
            let id = order[index];
            while index > 0 { order[index] = order[index - 1]; index -= 1; }
            order[0] = id;
            r.maps[i] = id;
        }
    }
    if r.bits.short { return false; }
    if r.gi == 0 { r.gi = 2; r.phase = MAP; }
    else {
        r.groups[1].trees = r.groups[1].types;
        var count: i64 = 0;
        for i in 3 {
            r.groups[i].base = count;
            count += r.groups[i].trees;
        }
        while r.trees.len < count { r.trees.push(Tree {}); }
        r.gi = 0;
        r.tree_at = 0;
        r.phase = TREES;
    }
    return true;
}

fn header(r: Reader&) -> bool {
    if r.phase == WINDOW {
        var w: i64 = 16;
        if take(r.bits, 1) != 0 {
            let a = take(r.bits, 3);
            if a != 0 { w = 17 + a; }
            else {
                let c = take(r.bits, 3);
                if c == 1 { return false; }
                w = if c == 0 { 17 } else { 8 + c };
            }
        }
        if r.bits.short { return false; }
        r.window = (1 << w) - 16;
        r.phase = META;
    } else if r.phase == META {
        let last = take(r.bits, 1) != 0;
        if last && take(r.bits, 1) != 0 {
            if !align_zero(r.bits) || r.bits.short { return false; }
            r.phase = DONE;
            return true;
        }
        let n = take(r.bits, 2) + 4;
        if n == 7 {
            if take(r.bits, 1) != 0 { return false; }
            let width = take(r.bits, 2);
            let size = take(r.bits, width * 8);
            if width > 1 && (size >> (8 * (width - 1))) == 0 { return false; }
            if !align_zero(r.bits) || r.bits.short { return false; }
            r.remaining = if width == 0 { 0 } else { size + 1 };
            r.phase = SKIP;
        } else {
            let size = take(r.bits, n * 4);
            if n > 4 && (size >> (4 * (n - 1))) == 0 { return false; }
            let plain = !last && take(r.bits, 1) != 0;
            if (plain && !align_zero(r.bits)) || r.bits.short { return false; }
            r.remaining = size + 1;
            r.gi = 0;
            r.phase = if plain { PLAIN } else { BLOCKS };
        }
        r.last = last;
    } else if r.phase == BLOCKS {
        if !block_group(r, r.gi) { return false; }
        r.gi += 1;
        if r.gi == 3 { r.phase = MODES; }
    } else if r.phase == MODES {
        r.post = take(r.bits, 2);
        r.direct = take(r.bits, 4) << r.post;
        for i in r.groups[0].types { r.modes[i] = take(r.bits, 2) as! u8; }
        if r.bits.short { return false; }
        r.gi = 0;
        r.phase = MAP;
    } else if r.phase == MAP {
        return begin_map(r);
    } else if r.phase == MAP_ITEM {
        return map_item(r);
    } else {
        let alphabet = if r.gi == 0 { 256 } else if r.gi == 1 { 704 }
                       else { 16 + r.direct + (48 << r.post) };
        if !tree(r.bits, r.trees[r.tree_at], alphabet) { return false; }
        r.tree_at += 1;
        if r.tree_at == r.groups[r.gi].base + r.groups[r.gi].trees {
            r.gi += 1;
            if r.gi == 3 { r.phase = COMMAND; }
        }
    }
    return true;
}

let CELLS: i64[11] = [0,1,0,1,8,9,2,16,10,17,18];
let INSERT_BASE: i64[24] = [0,1,2,3,4,5,6,8,10,14,18,26,34,50,66,98,130,194,322,578,1090,2114,6210,22594];
let INSERT_BITS: i64[24] = [0,0,0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,7,8,9,10,12,14,24];
let COPY_BASE: i64[24] = [2,3,4,5,6,7,8,9,10,12,14,18,22,30,38,54,70,102,134,198,326,582,1094,2118];
let COPY_BITS: i64[24] = [0,0,0,0,0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,7,8,9,10,24];

inline fn command(r: Reader&) -> bool {
    let id = r.groups[1].base + r.groups[1].current;
    let code = symbol(r.bits, r.trees[id]);
    let cell = CELLS[code >> 6];
    let ins = (cell & 24) + ((code >> 3) & 7);
    let copy = ((cell & 3) << 3) + (code & 7);
    let n = INSERT_BASE[ins] + take(r.bits, INSERT_BITS[ins]);
    let length = COPY_BASE[copy] + take(r.bits, COPY_BITS[copy]);
    if r.bits.short || n > r.remaining { return false; }
    r.groups[1].left -= 1;
    r.insert = n;
    r.length = length;
    r.implicit = code < 128;
    r.phase = INSERT;
    return true;
}

inline fn prev_at(r: const Reader&, dst: const u8[:], at: i64) -> u8, u8 {
    if at >= 2 { return dst[at - 1], dst[at - 2]; }
    if at == 1 { return dst[0], r.prev1; }
    return r.prev1, r.prev2;
}

// Called ONCE per codecs::decode() call at exit (and skipped if phase == DONE).
fn push_history(r: Reader&, src: const u8[:]) {
    let n = src.len;
    if n == 0 { return; }
    if n >= 2 {
        r.prev2 = src[n - 2];
        r.prev1 = src[n - 1];
    } else {
        r.prev2 = r.prev1;
        r.prev1 = src[0];
    }
    let win = r.window;
    if n >= win {
        if r.history.len < win {
            while r.history.len < win {
                let chunk = min(n, win - r.history.len);
                r.history.append(src[..chunk]);
            }
        }
        r.history[..win].move_from(src[n - win..n]);
        r.head = 0;
        return;
    }
    if r.history.len < win {
        let grow = min(win - r.history.len, n);
        r.history.append(src[..grow]);
        r.head += grow;
        if r.head == win { r.head = 0; }
        let rem = n - grow;
        if rem > 0 {
            r.history[..rem].move_from(src[grow..n]);
            r.head = rem;
        }
        return;
    }
    let first = min(n, win - r.head);
    r.history[r.head..r.head + first].move_from(src[..first]);
    if first < n {
        let rem = n - first;
        r.history[..rem].move_from(src[first..n]);
        r.head = rem;
    } else {
        r.head += first;
        if r.head == win { r.head = 0; }
    }
}

// Bulk copy `n` match bytes from dst[..at] and/or r.history into dst[at..at+n].
// History is updated once at the end of codecs::decode().
fn emit_copy(r: Reader&, dst: u8[:], at: i64&, dist: i64, n: i64) {
    let start = at;
    if dist <= start {
        if dist >= n {
            dst[start..start + n].move_from(dst[start - dist..start - dist + n]);
        } else if dist == 1 {
            let b = dst[start - 1];
            let seed = min(n, 16);
            var k: i64 = 0;
            while k < seed { dst[start + k] = b; k += 1; }
            var have = seed;
            while have < n {
                let step = min(have, n - have);
                dst[start + have..start + have + step].move_from(dst[start..start + step]);
                have += step;
            }
        } else {
            dst[start..start + dist].move_from(dst[start - dist..start]);
            var have = dist;
            while have < n {
                let step = min(have, n - have);
                dst[start + have..start + have + step].move_from(dst[start..start + step]);
                have += step;
            }
        }
    } else {
        let hist_dist = dist - start;
        let from_hist = min(n, hist_dist);
        let hlen = r.history.len;
        var pos = r.head - hist_dist;
        if pos < 0 { pos += hlen; }
        var done: i64 = 0;
        var rem = from_hist;
        while rem > 0 {
            let chunk = min(rem, hlen - pos);
            dst[start + done..start + done + chunk].move_from(r.history[pos..pos + chunk]);
            done += chunk;
            rem -= chunk;
            pos += chunk;
            if pos == hlen { pos = 0; }
        }
        if done < n {
            if dist == 1 {
                let b = dst[start];
                let seed = min(n - done, 16);
                var k: i64 = 0;
                while k < seed { dst[start + done + k] = b; k += 1; }
                var have = done + seed;
                while have < n {
                    let step = min(have - done, n - have);
                    dst[start + have..start + have + step].move_from(dst[start + done..start + done + step]);
                    have += step;
                }
            } else {
                var have = dist;
                while done < n {
                    let step = min(have, n - done);
                    dst[start + done..start + done + step].move_from(dst[..step]);
                    done += step;
                    have += step;
                }
            }
        }
    }
    at = start + n;
    r.remaining -= n;
    r.room -= n;
}

inline fn distance(r: Reader&, at: i64) -> bool {
    var code: i64 = 0;
    if !r.implicit {
        let ctx = min(3, r.length - 2);
        let id = r.groups[2].base + (r.maps[r.dist_map_base + r.groups[2].current * 4 + ctx] as i64);
        code = symbol(r.bits, r.trees[id]);
    }
    var dist: i64 = 0;
    if code < 4 { dist = r.recent[code]; }
    else if code < 16 {
        let n = (code - 4) % 6;
        let delta = (n >> 1) + 1;
        dist = r.recent[(code - 4) / 6] + (if (n & 1) == 0 { -delta } else { delta });
    } else if code < 16 + r.direct { dist = code - 15; }
    else {
        let index = code - 16 - r.direct;
        let high = index >> r.post;
        let low = index & ((1 << r.post) - 1);
        let n = (high >> 1) + 1;
        let base = ((2 + (high & 1)) << n) - 4;
        dist = ((base + take(r.bits, n)) << r.post) + low + r.direct + 1;
    }
    if r.bits.short || dist <= 0 { return false; }
    if !r.implicit { r.groups[2].left -= 1; }
    let max_hist = min(r.window, r.history.len + at);
    if dist > max_hist {
        r.transformed.clear();
        if !word(r.length, dist - max_hist - 1, r.transformed) || r.transformed.len > r.remaining { return false; }
        r.at = 0;
        r.phase = WORD;
    } else {
        if r.length > r.remaining { return false; }
        if code != 0 {
            r.recent[3] = r.recent[2]; r.recent[2] = r.recent[1];
            r.recent[1] = r.recent[0]; r.recent[0] = dist;
        }
        r.distance = dist;
        r.phase = COPY;
    }
    return true;
}

let DIST_REC_IDX: i64[12] = [0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1];
let DIST_REC_DELTA: i64[12] = [-1, 1, -2, 2, -3, 3, -1, 1, -2, 2, -3, 3];

inline fn fast_sym_nosingle(t: const Tree&, bb: u64&, bc: i64&) -> i64 {
    let e = t.table[(bb & LUT_MASK) as i64];
    if (e & LUT_SUB_BIT) == 0 {
        if e == 0 { return -1; }
        let len = (e & 15) as i64;
        bb >>= (len as u64);
        bc -= len;
        return (e >> 4) as i64;
    }
    if e != LUT_SLOW {
        let se = t.sub[(((e >> 6) & 0x7fff) as i64) + (((bb >> 9) & ((e & 63) as u64)) as i64)];
        let len = (se & 15) as i64;
        bb >>= (len as u64);
        bc -= len;
        return (se >> 4) as i64;
    }
    let sym, slen = symbol_slow_bits(t, bb, bc);
    if sym < 0 { return -1; }
    bb >>= (slen as u64);
    bc -= slen;
    return sym;
}

inline fn fast_sym(t: const Tree&, bb: u64&, bc: i64&) -> i64 {
    if t.single >= 0 { return t.single; }
    return fast_sym_nosingle(t, bb, bc);
}

// Fused 64-bit-bitbuffer COMMAND -> INSERT -> DISTANCE -> COPY loop.
// Returns false ONLY on corrupt stream data.
fn decode_fast(r: Reader&, in_bytes: const u8[:], bit_pos: i64&, dst: u8[:], at: i64&) -> bool {
    let ilen = in_bytes.len;
    let dlen = dst.len;
    var bp = bit_pos >> 3;
    if bp + 16 > ilen { return true; }

    let rem_shift = (bit_pos & 7) as u64;
    var bb: u64 = (binary::u32le(in_bytes, bp) as u64) >> rem_shift;
    bp += 4;
    var bc: i64 = 32 - (rem_shift as i64);

    let cmd_tid = r.groups[1].base + r.groups[1].current;
    let cmd_tree .= r.trees[cmd_tid];
    let lit_single_tree = r.groups[0].trees == 1;
    let dist_single_tree = r.groups[2].trees == 1;
    let lit_map_base = r.groups[0].current * 64;
    let lmap = r.maps[lit_map_base..lit_map_base + 64];
    let lit_tid0 = lmap[0] as i64;
    let lit_mode = r.modes[r.groups[0].current] as i64;
    let lut_base = 630 + 512 * lit_mode;
    let lut_a = DATA[lut_base..lut_base + 256];
    let lut_b = DATA[lut_base + 256..lut_base + 512];
    let dist_base = r.groups[2].base;
    let dist_map_off = r.dist_map_base + r.groups[2].current * 4;
    let dmap = r.maps[dist_map_off..dist_map_off + 4];
    let dist_tid0 = dist_base + (dmap[0] as i64);
    assert(lmap.len == 64 && lut_a.len == 256 && lut_b.len == 256 && dmap.len == 4);
    let post = r.post;
    let direct = r.direct;
    let post_mask = (1 << post) - 1;
    let win = r.window;
    let hlen = r.history.len;

    var remaining = r.remaining;
    var room = r.room;
    var cmd_left = r.groups[1].left;
    var lit_left = r.groups[0].left;
    var dist_left = r.groups[2].left;
    var rec0 = r.recent[0];
    var rec1 = r.recent[1];
    var rec2 = r.recent[2];
    var rec3 = r.recent[3];

    // Ultra-tight specialized fast path when all 3 alphabets use a single
    // non-degenerate Huffman tree (standard for JSON/text/binary Brotli streams):
    // keeps phase/insert/length/implicit in registers and hoists all 3 LUTs.
    if r.phase == COMMAND && lit_single_tree && dist_single_tree
        && cmd_tree.single < 0 && r.trees[lit_tid0].single < 0 && r.trees[dist_tid0].single < 0 {
        let cmd_tab = cmd_tree.table[..512];
        let lit_tree .= r.trees[lit_tid0];
        let lit_tab = lit_tree.table[..512];
        let dist_tree .= r.trees[dist_tid0];
        let dist_tab = dist_tree.table[..512];
        assert(cmd_tab.len == 512 && lit_tab.len == 512 && dist_tab.len == 512);
        let in_lim = ilen - 16;
        while remaining > 0 && at < dlen && cmd_left > 0 && bp <= in_lim {
            if bc < 32 {
                bb |= binary::u64le(in_bytes, bp) << (bc as u64);
                bp += (63 - bc) >> 3;
                bc |= 56;
            }
            var ce = cmd_tab[(bb & 511) as i64];
            var code: i64 = 0;
            if (ce & LUT_SUB_BIT) == 0 {
                if ce == 0 { return false; }
                let cl = (ce & 15) as i64;
                bb >>= (cl as u64); bc -= cl;
                code = (ce >> 4) as i64;
            } else {
                code = fast_sym_nosingle(cmd_tree, bb, bc);
                if code < 0 { return false; }
            }
            let cell = CELLS[code >> 6];
            let ins = (cell & 24) + ((code >> 3) & 7);
            let copy = ((cell & 3) << 3) + (code & 7);
            let ib = INSERT_BITS[ins];
            var ins_len = INSERT_BASE[ins];
            if ib != 0 {
                if bc < ib {
                    bb |= binary::u64le(in_bytes, bp) << (bc as u64);
                    bp += (63 - bc) >> 3; bc |= 56;
                }
                ins_len += (bb & (((1 as u64) << (ib as u64)) - 1)) as! i64;
                bb >>= (ib as u64); bc -= ib;
            }
            let cb = COPY_BITS[copy];
            var copy_len = COPY_BASE[copy];
            if cb != 0 {
                if bc < cb {
                    bb |= binary::u64le(in_bytes, bp) << (bc as u64);
                    bp += (63 - bc) >> 3; bc |= 56;
                }
                copy_len += (bb & (((1 as u64) << (cb as u64)) - 1)) as! i64;
                bb >>= (cb as u64); bc -= cb;
            }
            if ins_len > remaining { return false; }
            cmd_left -= 1;
            let implicit = code < 128;

            if ins_len > 0 {
                let want = min(ins_len, min(dlen - at, lit_left));
                if want == 0 {
                    r.insert = ins_len; r.length = copy_len; r.implicit = implicit; r.phase = INSERT;
                    break;
                }
                let start_at = at;
                var done: i64 = 0;
                while done < want {
                    if bc < 16 {
                        if bp + 8 > ilen { break; }
                        bb |= binary::u64le(in_bytes, bp) << (bc as u64);
                        bp += (63 - bc) >> 3; bc |= 56;
                    }
                    let le = lit_tab[(bb & 511) as i64];
                    if (le & LUT_SUB_BIT) == 0 {
                        if le == 0 { return false; }
                        let ll = (le & 15) as i64;
                        bb >>= (ll as u64); bc -= ll;
                        dst[start_at + done] = (le >> 4) as! u8;
                    } else {
                        let lsym = fast_sym_nosingle(lit_tree, bb, bc);
                        if lsym < 0 { return false; }
                        dst[start_at + done] = lsym as! u8;
                    }
                    done += 1;
                }
                at = start_at + done;
                remaining -= done;
                room -= done;
                lit_left -= done;
                if done < ins_len {
                    r.insert = ins_len - done; r.length = copy_len; r.implicit = implicit; r.phase = INSERT;
                    break;
                }
            }
            if remaining == 0 { r.phase = INSERT; r.insert = 0; break; }
            if (!implicit && dist_left == 0) || bp > in_lim {
                r.insert = 0; r.length = copy_len; r.implicit = implicit; r.phase = DISTANCE;
                break;
            }
            var dcode: i64 = 0;
            if !implicit {
                if bc < 32 {
                    bb |= binary::u64le(in_bytes, bp) << (bc as u64);
                    bp += (63 - bc) >> 3; bc |= 56;
                }
                let de = dist_tab[(bb & 511) as i64];
                if (de & LUT_SUB_BIT) == 0 {
                    if de == 0 { return false; }
                    let dl = (de & 15) as i64;
                    bb >>= (dl as u64); bc -= dl;
                    dcode = (de >> 4) as i64;
                } else {
                    dcode = fast_sym_nosingle(dist_tree, bb, bc);
                    if dcode < 0 { return false; }
                }
            }
            var dist: i64 = 0;
            if dcode < 4 {
                dist = if dcode == 0 { rec0 } else if dcode == 1 { rec1 } else if dcode == 2 { rec2 } else { rec3 };
            } else if dcode < 16 {
                let ci = dcode - 4;
                dist = (if DIST_REC_IDX[ci] == 0 { rec0 } else { rec1 }) + DIST_REC_DELTA[ci];
            } else if dcode < 16 + direct {
                dist = dcode - 15;
            } else {
                let index = dcode - 16 - direct;
                let high = index >> post;
                let low = index & post_mask;
                let nb = (high >> 1) + 1;
                if bc < nb {
                    bb |= binary::u64le(in_bytes, bp) << (bc as u64);
                    bp += (63 - bc) >> 3; bc |= 56;
                }
                let base = ((2 + (high & 1)) << nb) - 4;
                let extra = (bb & (((1 as u64) << (nb as u64)) - 1)) as! i64;
                bb >>= (nb as u64); bc -= nb;
                dist = ((base + extra) << post) + low + direct + 1;
            }
            if dist <= 0 { return false; }
            if !implicit { dist_left -= 1; }
            let max_hist = min(win, hlen + at);
            if dist > max_hist {
                r.transformed.clear();
                if !word(copy_len, dist - max_hist - 1, r.transformed) || r.transformed.len > remaining { return false; }
                let wlen = r.transformed.len;
                let take = min(dlen - at, wlen);
                if take > 0 {
                    dst[at..at + take].move_from(r.transformed[..take]);
                    at += take; remaining -= take; room -= take;
                }
                if take < wlen { r.at = take; r.phase = WORD; break; }
                continue;
            }
            if copy_len > remaining { return false; }
            if dcode != 0 {
                rec3 = rec2; rec2 = rec1; rec1 = rec0; rec0 = dist;
            }
            let n = min(dlen - at, copy_len);
            if n > 0 {
                if dist <= at {
                    if dist >= n {
                        let sbase = at - dist;
                        if n == 8 {
                            dst[at..at + 8].move_from(dst[sbase..sbase + 8]);
                        } else if n > 8 && n <= 16 {
                            dst[at..at + 8].move_from(dst[sbase..sbase + 8]);
                            dst[at + n - 8..at + n].move_from(dst[sbase + n - 8..sbase + n]);
                        } else if n == 4 {
                            dst[at..at + 4].move_from(dst[sbase..sbase + 4]);
                        } else if n > 4 && n < 8 {
                            dst[at..at + 4].move_from(dst[sbase..sbase + 4]);
                            dst[at + n - 4..at + n].move_from(dst[sbase + n - 4..sbase + n]);
                        } else if n < 4 {
                            var k: i64 = 0;
                            while k < n { dst[at + k] = dst[sbase + k]; k += 1; }
                        } else if n <= 32 {
                            dst[at..at + 16].move_from(dst[sbase..sbase + 16]);
                            dst[at + n - 16..at + n].move_from(dst[sbase + n - 16..sbase + n]);
                        } else {
                            dst[at..at + n].move_from(dst[sbase..sbase + n]);
                        }
                    } else if dist == 1 {
                        let b = dst[at - 1];
                        if n <= 16 {
                            var k: i64 = 0;
                            while k < n { dst[at + k] = b; k += 1; }
                        } else {
                            dst[at] = b; dst[at + 1] = b; dst[at + 2] = b; dst[at + 3] = b;
                            dst[at + 4] = b; dst[at + 5] = b; dst[at + 6] = b; dst[at + 7] = b;
                            dst[at + 8..at + 16].move_from(dst[at..at + 8]);
                            var have: i64 = 16;
                            if n >= 32 {
                                dst[at + 16..at + 32].move_from(dst[at..at + 16]);
                                have = 32;
                                while have + 32 <= n {
                                    dst[at + have..at + have + 32].move_from(dst[at..at + 32]);
                                    have += 32;
                                }
                            }
                            if have < n {
                                if n - have <= 16 {
                                    dst[at + n - 16..at + n].move_from(dst[at..at + 16]);
                                } else {
                                    dst[at + n - 32..at + n].move_from(dst[at..at + 32]);
                                }
                            }
                        }
                    } else {
                        dst[at..at + dist].move_from(dst[at - dist..at]);
                        var have = dist;
                        while have < n {
                            let step = min(have, n - have);
                            dst[at + have..at + have + step].move_from(dst[at..at + step]);
                            have += step;
                        }
                    }
                    at += n; remaining -= n; room -= n;
                } else {
                    r.remaining = remaining; r.room = room;
                    emit_copy(r, dst, at, dist, n);
                    remaining = r.remaining; room = r.room;
                }
            }
            if n < copy_len {
                r.length = copy_len - n; r.distance = dist; r.phase = COPY;
                break;
            }
        }
        r.remaining = remaining;
        r.room = room;
        r.groups[1].left = cmd_left;
        r.groups[0].left = lit_left;
        r.groups[2].left = dist_left;
        r.recent[0] = rec0;
        r.recent[1] = rec1;
        r.recent[2] = rec2;
        r.recent[3] = rec3;
        bit_pos = bp * 8 - bc;
        return true;
    }

    while remaining > 0 && at < dlen {
        if r.phase == COMMAND {
            if cmd_left == 0 || bp + 16 > ilen { break; }
            if bc < 32 {
                bb |= binary::u64le(in_bytes, bp) << (bc as u64);
                bp += (63 - bc) >> 3;
                bc |= 56;
            }
            let code = fast_sym(cmd_tree, bb, bc);
            if code < 0 { return false; }
            let cell = CELLS[code >> 6];
            let ins = (cell & 24) + ((code >> 3) & 7);
            let copy = ((cell & 3) << 3) + (code & 7);
            let ib = INSERT_BITS[ins];
            if ib != 0 {
                if bc < ib {
                    bb |= binary::u64le(in_bytes, bp) << (bc as u64);
                    bp += (63 - bc) >> 3;
                    bc |= 56;
                }
                r.insert = INSERT_BASE[ins] + ((bb & (((1 as u64) << (ib as u64)) - 1)) as! i64);
                bb >>= (ib as u64); bc -= ib;
            } else {
                r.insert = INSERT_BASE[ins];
            }
            let cb = COPY_BITS[copy];
            if cb != 0 {
                if bc < cb {
                    bb |= binary::u64le(in_bytes, bp) << (bc as u64);
                    bp += (63 - bc) >> 3;
                    bc |= 56;
                }
                r.length = COPY_BASE[copy] + ((bb & (((1 as u64) << (cb as u64)) - 1)) as! i64);
                bb >>= (cb as u64); bc -= cb;
            } else {
                r.length = COPY_BASE[copy];
            }
            if r.insert > remaining { return false; }
            cmd_left -= 1;
            r.implicit = code < 128;
            r.phase = INSERT;
        }

        if r.phase == INSERT {
            if r.insert > 0 {
                let want = min(r.insert, min(dlen - at, lit_left));
                if want == 0 { break; }
                let start_at = at;
                var done: i64 = 0;
                if lit_single_tree {
                    let lt .= r.trees[lit_tid0];
                    if lt.single >= 0 {
                        let b = lt.single as! u8;
                        while done < want { dst[start_at + done] = b; done += 1; }
                    } else {
                        while done + 3 <= want {
                            if bc < 45 {
                                if bp + 8 > ilen { break; }
                                bb |= binary::u64le(in_bytes, bp) << (bc as u64);
                                bp += (63 - bc) >> 3;
                                bc |= 56;
                            }
                            let lit0 = fast_sym_nosingle(lt, bb, bc);
                            if lit0 < 0 { return false; }
                            dst[start_at + done] = lit0 as! u8;
                            let lit1 = fast_sym_nosingle(lt, bb, bc);
                            if lit1 < 0 { return false; }
                            dst[start_at + done + 1] = lit1 as! u8;
                            let lit2 = fast_sym_nosingle(lt, bb, bc);
                            if lit2 < 0 { return false; }
                            dst[start_at + done + 2] = lit2 as! u8;
                            done += 3;
                        }
                        while done < want {
                            if bc < 16 {
                                if bp + 8 > ilen { break; }
                                bb |= binary::u64le(in_bytes, bp) << (bc as u64);
                                bp += (63 - bc) >> 3;
                                bc |= 56;
                            }
                            let lit = fast_sym_nosingle(lt, bb, bc);
                            if lit < 0 { return false; }
                            dst[start_at + done] = lit as! u8;
                            done += 1;
                        }
                    }
                } else {
                    var p1, p2 = prev_at(r, dst, start_at);
                    while done + 2 <= want {
                        if bc < 30 {
                            if bp + 8 > ilen { break; }
                            bb |= binary::u64le(in_bytes, bp) << (bc as u64);
                            bp += (63 - bc) >> 3;
                            bc |= 56;
                        }
                        let tid0 = lmap[(lut_a[p1 as i64] | lut_b[p2 as i64]) as i64] as i64;
                        let lit0 = fast_sym(r.trees[tid0], bb, bc);
                        if lit0 < 0 { return false; }
                        let b0 = lit0 as! u8;
                        dst[start_at + done] = b0;
                        let tid1 = lmap[(lut_a[b0 as i64] | lut_b[p1 as i64]) as i64] as i64;
                        let lit1 = fast_sym(r.trees[tid1], bb, bc);
                        if lit1 < 0 { return false; }
                        let b1 = lit1 as! u8;
                        dst[start_at + done + 1] = b1;
                        p2 = b0;
                        p1 = b1;
                        done += 2;
                    }
                    while done < want {
                        if bc < 16 {
                            if bp + 8 > ilen { break; }
                            bb |= binary::u64le(in_bytes, bp) << (bc as u64);
                            bp += (63 - bc) >> 3;
                            bc |= 56;
                        }
                        let tid = lmap[(lut_a[p1 as i64] | lut_b[p2 as i64]) as i64] as i64;
                        let lit = fast_sym(r.trees[tid], bb, bc);
                        if lit < 0 { return false; }
                        let b = lit as! u8;
                        dst[start_at + done] = b;
                        p2 = p1;
                        p1 = b;
                        done += 1;
                    }
                }
                at = start_at + done;
                remaining -= done;
                room -= done;
                lit_left -= done;
                r.insert -= done;
                if r.insert > 0 { break; }
            }
            if remaining == 0 { break; }
            r.phase = DISTANCE;
        }

        if r.phase == DISTANCE {
            if (!r.implicit && dist_left == 0) || bp + 16 > ilen { break; }
            var code: i64 = 0;
            if !r.implicit {
                if bc < 32 {
                    bb |= binary::u64le(in_bytes, bp) << (bc as u64);
                    bp += (63 - bc) >> 3;
                    bc |= 56;
                }
                let ctx = min(3, r.length - 2);
                let tid = dist_base + (dmap[ctx] as i64);
                code = fast_sym(r.trees[tid], bb, bc);
                if code < 0 { return false; }
            }
            var dist: i64 = 0;
            if code < 4 {
                dist = if code == 0 { rec0 } else if code == 1 { rec1 } else if code == 2 { rec2 } else { rec3 };
            } else if code < 16 {
                let ci = code - 4;
                dist = (if DIST_REC_IDX[ci] == 0 { rec0 } else { rec1 }) + DIST_REC_DELTA[ci];
            } else if code < 16 + direct {
                dist = code - 15;
            } else {
                let index = code - 16 - direct;
                let high = index >> post;
                let low = index & post_mask;
                let nb = (high >> 1) + 1;
                if bc < nb {
                    bb |= binary::u64le(in_bytes, bp) << (bc as u64);
                    bp += (63 - bc) >> 3;
                    bc |= 56;
                }
                let base = ((2 + (high & 1)) << nb) - 4;
                let extra = (bb & (((1 as u64) << (nb as u64)) - 1)) as! i64;
                bb >>= (nb as u64); bc -= nb;
                dist = ((base + extra) << post) + low + direct + 1;
            }
            if dist <= 0 { return false; }
            if !r.implicit { dist_left -= 1; }
            let max_hist = min(win, hlen + at);
            if dist > max_hist {
                r.transformed.clear();
                if !word(r.length, dist - max_hist - 1, r.transformed) || r.transformed.len > remaining { return false; }
                let wlen = r.transformed.len;
                let take = min(dlen - at, wlen);
                if take > 0 {
                    dst[at..at + take].move_from(r.transformed[..take]);
                    at += take;
                    remaining -= take;
                    room -= take;
                }
                if take == wlen {
                    r.phase = COMMAND;
                    continue;
                }
                r.at = take;
                r.phase = WORD;
                break;
            }
            if r.length > remaining { return false; }
            if code != 0 {
                rec3 = rec2; rec2 = rec1; rec1 = rec0; rec0 = dist;
            }
            let n = min(dlen - at, r.length);
            if n > 0 {
                if dist <= at {
                    if dist >= n {
                        let sbase = at - dist;
                        if n == 8 {
                            dst[at..at + 8].move_from(dst[sbase..sbase + 8]);
                        } else if n > 8 && n <= 16 {
                            dst[at..at + 8].move_from(dst[sbase..sbase + 8]);
                            dst[at + n - 8..at + n].move_from(dst[sbase + n - 8..sbase + n]);
                        } else if n == 4 {
                            dst[at..at + 4].move_from(dst[sbase..sbase + 4]);
                        } else if n > 4 && n < 8 {
                            dst[at..at + 4].move_from(dst[sbase..sbase + 4]);
                            dst[at + n - 4..at + n].move_from(dst[sbase + n - 4..sbase + n]);
                        } else if n < 4 {
                            var k: i64 = 0;
                            while k < n { dst[at + k] = dst[sbase + k]; k += 1; }
                        } else if n <= 32 {
                            dst[at..at + 16].move_from(dst[sbase..sbase + 16]);
                            dst[at + n - 16..at + n].move_from(dst[sbase + n - 16..sbase + n]);
                        } else {
                            dst[at..at + n].move_from(dst[sbase..sbase + n]);
                        }
                    } else if dist == 1 {
                        let b = dst[at - 1];
                        if n <= 16 {
                            var k: i64 = 0;
                            while k < n { dst[at + k] = b; k += 1; }
                        } else {
                            dst[at] = b; dst[at + 1] = b; dst[at + 2] = b; dst[at + 3] = b;
                            dst[at + 4] = b; dst[at + 5] = b; dst[at + 6] = b; dst[at + 7] = b;
                            dst[at + 8..at + 16].move_from(dst[at..at + 8]);
                            var have: i64 = 16;
                            if n >= 32 {
                                dst[at + 16..at + 32].move_from(dst[at..at + 16]);
                                have = 32;
                                while have + 32 <= n {
                                    dst[at + have..at + have + 32].move_from(dst[at..at + 32]);
                                    have += 32;
                                }
                            }
                            if have < n {
                                if n - have <= 16 {
                                    dst[at + n - 16..at + n].move_from(dst[at..at + 16]);
                                } else {
                                    dst[at + n - 32..at + n].move_from(dst[at..at + 32]);
                                }
                            }
                        }
                    } else {
                        dst[at..at + dist].move_from(dst[at - dist..at]);
                        var have = dist;
                        while have < n {
                            let step = min(have, n - have);
                            dst[at + have..at + have + step].move_from(dst[at..at + step]);
                            have += step;
                        }
                    }
                    at += n;
                    remaining -= n;
                    room -= n;
                } else {
                    r.remaining = remaining;
                    r.room = room;
                    emit_copy(r, dst, at, dist, n);
                    remaining = r.remaining;
                    room = r.room;
                }
                r.length -= n;
            }
            if r.length == 0 {
                r.phase = COMMAND;
            } else {
                r.distance = dist;
                r.phase = COPY;
                break;
            }
        } else {
            break;
        }
    }

    r.remaining = remaining;
    r.room = room;
    r.groups[1].left = cmd_left;
    r.groups[0].left = lit_left;
    r.groups[2].left = dist_left;
    r.recent[0] = rec0;
    r.recent[1] = rec1;
    r.recent[2] = rec2;
    r.recent[3] = rec3;
    bit_pos = bp * 8 - bc;
    return true;
}

// Fast literal run decoder (fallback for multi-block-type or tail of buffer).
fn decode_literals(r: Reader&, dst: u8[:], at: i64&) -> bool {
    let want = min(r.insert, min(dst.len - at, r.groups[0].left));
    if want <= 0 { return true; }
    let group_id = r.groups[0].current;
    let start_at = at;
    if r.groups[0].trees == 1 {
        let id = r.maps[group_id * 64] as i64;
        if r.trees[id].single >= 0 {
            let b = r.trees[id].single as! u8;
            var k: i64 = 0;
            while k < want { dst[start_at + k] = b; k += 1; }
            at = start_at + want;
            r.remaining -= want;
            r.room -= want;
            r.groups[0].left -= want;
            r.insert -= want;
            return true;
        }
        var done: i64 = 0;
        let total_bits = r.bits.bytes.len * 8;
        var bit = r.bits.bit;
        while done < want && bit + 24 <= total_bits {
            let pos = bit >> 3;
            let word = (r.bits.bytes[pos] as u64)
                | ((r.bits.bytes[pos + 1] as u64) << 8)
                | ((r.bits.bytes[pos + 2] as u64) << 16);
            let bits = word >> ((bit & 7) as u64);
            let e = r.trees[id].table[(bits & LUT_MASK) as i64];
            if (e & LUT_SUB_BIT) == 0 && e != 0 {
                dst[start_at + done] = (e >> 4) as! u8;
                bit += (e & 15) as i64;
                done += 1;
            } else {
                let sym, slen = symbol_slow_bits(r.trees[id], bits, total_bits - bit);
                if sym < 0 { break; }
                dst[start_at + done] = sym as! u8;
                bit += slen;
                done += 1;
            }
        }
        if done > 0 {
            r.bits.bit = bit;
            at = start_at + done;
            r.remaining -= done;
            r.room -= done;
            r.groups[0].left -= done;
            r.insert -= done;
            return true;
        }
        let lit = symbol(r.bits, r.trees[id]);
        if r.bits.short { return false; }
        dst[at] = lit as! u8;
        at += 1;
        r.remaining -= 1;
        r.room -= 1;
        r.groups[0].left -= 1;
        r.insert -= 1;
        return true;
    }

    let mode = r.modes[group_id] as i64;
    let map_base = group_id * 64;
    var p1, p2 = prev_at(r, dst, start_at);
    var done: i64 = 0;
    let total_bits = r.bits.bytes.len * 8;
    var bit = r.bits.bit;
    while done < want && bit + 24 <= total_bits {
        let ctx = context(mode, p1, p2);
        let tid = r.maps[map_base + ctx] as i64;
        var lit: i64 = 0;
        if r.trees[tid].single >= 0 {
            lit = r.trees[tid].single;
        } else {
            let pos = bit >> 3;
            let word = (r.bits.bytes[pos] as u64)
                | ((r.bits.bytes[pos + 1] as u64) << 8)
                | ((r.bits.bytes[pos + 2] as u64) << 16);
            let bits = word >> ((bit & 7) as u64);
            let e = r.trees[tid].table[(bits & LUT_MASK) as i64];
            if (e & LUT_SUB_BIT) == 0 && e != 0 {
                lit = (e >> 4) as i64;
                bit += (e & 15) as i64;
            } else {
                let sym, slen = symbol_slow_bits(r.trees[tid], bits, total_bits - bit);
                if sym < 0 { break; }
                lit = sym;
                bit += slen;
            }
        }
        let b = lit as! u8;
        dst[start_at + done] = b;
        p2 = p1;
        p1 = b;
        done += 1;
    }
    if done > 0 {
        r.bits.bit = bit;
        at = start_at + done;
        r.remaining -= done;
        r.room -= done;
        r.groups[0].left -= done;
        r.insert -= done;
        return true;
    }
    let np1, np2 = prev_at(r, dst, at);
    let ctx = context(mode, np1, np2);
    let id = r.maps[map_base + ctx] as i64;
    let lit = symbol(r.bits, r.trees[id]);
    if r.bits.short { return false; }
    dst[at] = lit as! u8;
    at += 1;
    r.remaining -= 1;
    r.room -= 1;
    r.groups[0].left -= 1;
    r.insert -= 1;
    return true;
}

// Commit a switch independently so a short following symbol never double
// consumes its type or length code. Only completed productions change output.
fn step(r: Reader&, dst: u8[:], at: i64&) -> bool {
    if r.phase == PLAIN || r.phase == SKIP {
        if r.remaining > 0 {
            let byte_pos = r.bits.bit >> 3;
            let avail = r.bits.bytes.len - byte_pos;
            if avail <= 0 { r.bits.short = true; return false; }
            if r.phase == SKIP {
                let n = min(r.remaining, avail);
                r.bits.bit += n * 8;
                r.remaining -= n;
                return true;
            }
            let n = min(r.remaining, min(dst.len - at, avail));
            dst[at..at + n].move_from(r.bits.bytes[byte_pos..byte_pos + n]);
            r.bits.bit += n * 8;
            at += n;
            r.remaining -= n;
            r.room -= n;
            return true;
        }
    } else if r.phase < COMMAND {
        return header(r);
    } else if r.remaining > 0 {
        if r.phase == COMMAND {
            if r.groups[1].left == 0 { return switch_block(r, 1); }
            return command(r);
        }
        if r.phase == INSERT {
            if r.insert == 0 { r.phase = DISTANCE; return true; }
            if r.groups[0].left == 0 { return switch_block(r, 0); }
            return decode_literals(r, dst, at);
        }
        if r.phase == DISTANCE {
            if !r.implicit && r.groups[2].left == 0 { return switch_block(r, 2); }
            return distance(r, at);
        }
        if r.phase == WORD {
            let n = min(dst.len - at, r.transformed.len - r.at);
            if n > 0 {
                dst[at..at + n].move_from(r.transformed[r.at..r.at + n]);
                at += n;
                r.at += n;
                r.remaining -= n;
                r.room -= n;
            }
            if r.at == r.transformed.len { r.phase = COMMAND; }
        } else {
            let n = min(dst.len - at, r.length);
            if n > 0 {
                emit_copy(r, dst, at, r.distance, n);
                r.length -= n;
            }
            if r.length == 0 { r.phase = COMMAND; }
        }
        return true;
    }
    if r.last {
        if !align_zero(r.bits) || r.bits.short { return false; }
        r.phase = DONE;
    } else { r.phase = META; }
    return true;
}

fn refill(b: Input&, src: const u8[:], cap: i64 = 16384) -> i64 {
    let drop = b.bit >> 3;
    let keep = b.bytes.len - drop;
    if drop > 0 {
        if keep > 0 { b.bytes[..keep].move_from(b.bytes[drop..drop + keep]); }
        b.bytes.resize(keep);
        b.bit &= 7;
    }
    let lim = if cap > keep { cap - keep } else { 0 };
    let n = min(src.len, lim);
    if n > 0 { b.bytes.append(src[..n]); }
    b.short = false;
    return n;
}
