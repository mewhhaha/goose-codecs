namespace brread;

import std;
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
    switch_tree: Tree = Tree {},
    length_tree: Tree = Tree {},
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
    recent: i64[4] = [4,11,15,16],
    groups: Group[3] = [Group {}; 3],
    gi: i64 = 0,
    post: i64 = 0,
    direct: i64 = 0,
    modes: i64[256] = [0; 256],
    maps: u8[17408] = [0; 17408],
    map_tree: Tree = Tree {},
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

fn block_length(b: Input&, g: const Group&) -> i64 {
    let id = symbol(b,g.length_tree);
    return BLOCK_BASE[id] + take(b,BLOCK_BITS[id]);
}

// Each block type has its own history of the last two block switches.
fn switch_block(b: Input&, g: Group&) -> bool {
    if g.left != 0 { return true; }
    let code = symbol(b,g.switch_tree);
    let count = block_length(b,g);
    if b.short { return false; }
    let next = if code == 0 { g.previous } else if code == 1 { g.current+1 } else { code-2 };
    g.previous = g.current;
    g.current = next % g.types;
    g.left = count;
    return true;
}

fn block_group(b: Input&, g: Group&) -> bool {
    g.types = count_code(b);
    g.current = 0;
    g.previous = 1;
    g.left = 1 << 30;
    if g.types > 1 {
        if !tree(b,g.switch_tree,g.types+2) || !tree(b,g.length_tree,26) { return false; }
        g.left = block_length(b,g);
    }
    return !b.short;
}

fn begin_map(r: Reader&) -> bool {
    let count = count_code(r.bits);
    let rle = if count > 1 && take(r.bits,1) != 0 { take(r.bits,4)+1 } else { 0 };
    if r.bits.short { return false; }
    if count > 1 && !tree(r.bits,r.map_tree,count+rle) { return false; }
    r.rle = rle;
    r.groups[r.gi].trees = count;
    r.map_at = if r.gi == 0 { 0 } else { 16384 };
    r.map_end = r.map_at + r.groups[r.gi].types*(if r.gi == 0 { 64 } else { 4 });
    if count == 1 {
        for i in r.map_at..r.map_end { r.maps[i] = 0; }
        r.map_at = r.map_end;
    }
    r.phase = MAP_ITEM;
    return true;
}

fn map_item(r: Reader&) -> bool {
    if r.map_at < r.map_end {
        let sym = symbol(r.bits,r.map_tree);
        let run = sym > 0 && sym <= r.rle;
        let n = if run { (1 << sym) + take(r.bits,sym) } else { 1 };
        if r.bits.short || n > r.map_end-r.map_at { return false; }
        let value = if sym > r.rle { sym-r.rle } else { 0 };
        for _ in n { r.maps[r.map_at] = value as u8; r.map_at += 1; }
        return true;
    }
    if r.groups[r.gi].trees > 1 && take(r.bits,1) != 0 {
        var order: u8[256] = [0; 256];
        for i in 256 { order[i] = i as u8; }
        let start = if r.gi == 0 { 0 } else { 16384 };
        for i in start..r.map_end {
            var index = r.maps[i] as i64;
            let id = order[index];
            while index > 0 { order[index] = order[index-1]; index -= 1; }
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
        r.trees.resize(count,Tree {});
        r.gi = 0;
        r.tree_at = 0;
        r.phase = TREES;
    }
    return true;
}

fn header(r: Reader&) -> bool {
    if r.phase == WINDOW {
        var w: i64 = 16;
        if take(r.bits,1) != 0 {
            let a = take(r.bits,3);
            if a != 0 { w = 17+a; }
            else {
                let c = take(r.bits,3);
                if c == 1 { return false; }
                w = if c == 0 { 17 } else { 8+c };
            }
        }
        if r.bits.short { return false; }
        r.window = (1 << w)-16;
        r.phase = META;
    } else if r.phase == META {
        let last = take(r.bits,1) != 0;
        if last && take(r.bits,1) != 0 {
            if !align_zero(r.bits) || r.bits.short { return false; }
            r.phase = DONE;
            return true;
        }
        let n = take(r.bits,2)+4;
        if n == 7 {
            if take(r.bits,1) != 0 { return false; }
            let width = take(r.bits,2);
            let size = take(r.bits,width*8);
            if width > 1 && (size >> (8*(width-1))) == 0 { return false; }
            if !align_zero(r.bits) || r.bits.short { return false; }
            r.remaining = if width == 0 { 0 } else { size+1 };
            r.phase = SKIP;
        } else {
            let size = take(r.bits,n*4);
            if n > 4 && (size >> (4*(n-1))) == 0 { return false; }
            let plain = !last && take(r.bits,1) != 0;
            if (plain && !align_zero(r.bits)) || r.bits.short { return false; }
            r.remaining = size+1;
            r.gi = 0;
            r.phase = if plain { PLAIN } else { BLOCKS };
        }
        r.last = last;
    } else if r.phase == BLOCKS {
        if !block_group(r.bits,r.groups[r.gi]) { return false; }
        r.gi += 1;
        if r.gi == 3 { r.phase = MODES; }
    } else if r.phase == MODES {
        r.post = take(r.bits,2);
        r.direct = take(r.bits,4) << r.post;
        for i in r.groups[0].types { r.modes[i] = take(r.bits,2); }
        if r.bits.short { return false; }
        r.gi = 0;
        r.phase = MAP;
    } else if r.phase == MAP {
        return begin_map(r);
    } else if r.phase == MAP_ITEM {
        return map_item(r);
    } else {
        let alphabet = if r.gi == 0 { 256 } else if r.gi == 1 { 704 }
                       else { 16+r.direct+(48 << r.post) };
        if !tree(r.bits,r.trees[r.tree_at],alphabet) { return false; }
        r.tree_at += 1;
        if r.tree_at == r.groups[r.gi].base + r.groups[r.gi].trees {
            r.gi += 1;
            if r.gi == 3 { r.phase = COMMAND; }
        }
    }
    return true;
}

let CELLS: i64[11] = [0,1,0,1,8,9,2,16,10,17,18];
let INSERT_BITS: i64[24] = [0,0,0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,7,8,9,10,12,14,24];
let COPY_BITS: i64[24] = [0,0,0,0,0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,7,8,9,10,24];

fn command(r: Reader&) -> bool {
    let id = r.groups[1].base+r.groups[1].current;
    let code = symbol(r.bits,r.trees[id]);
    let cell = CELLS[code >> 6];
    let ins = (cell & 24) + ((code >> 3) & 7);
    let copy = ((cell & 3) << 3) + (code & 7);
    var n = take(r.bits,INSERT_BITS[ins]);
    var length = 2+take(r.bits,COPY_BITS[copy]);
    if r.bits.short { return false; }
    for i in ins { n += 1 << INSERT_BITS[i]; }
    for i in copy { length += 1 << COPY_BITS[i]; }
    if n > r.remaining { return false; }
    r.groups[1].left -= 1;
    r.insert = n;
    r.length = length;
    r.implicit = code < 128;
    r.phase = INSERT;
    return true;
}

fn back(r: const Reader&, distance: i64) -> u8 {
    if distance > r.history.len { return 0; }
    let at = r.head-distance;
    return r.history[if at >= 0 { at } else { at+r.history.len }];
}

fn emit(r: Reader&, dst: u8[:], at: i64&, byte: u8) {
    dst[at] = byte;
    at += 1;
    if r.history.len < r.window { r.history.push(byte); }
    else { r.history[r.head] = byte; }
    r.head += 1;
    if r.head == r.window { r.head = 0; }
    r.remaining -= 1;
    r.room -= 1;
}

fn distance(r: Reader&) -> bool {
    var code: i64 = 0;
    if !r.implicit {
        let ctx = min(3,r.length-2);
        let id = r.groups[2].base + r.maps[16384+r.groups[2].current*4+ctx];
        code = symbol(r.bits,r.trees[id]);
    }
    var dist: i64 = 0;
    if code < 4 { dist = r.recent[code]; }
    else if code < 16 {
        let n = (code-4)%6;
        let delta = (n >> 1)+1;
        dist = r.recent[(code-4)/6] + (if (n & 1) == 0 { -delta } else { delta });
    } else if code < 16+r.direct { dist = code-15; }
    else {
        let index = code-16-r.direct;
        let high = index >> r.post;
        let low = index & ((1 << r.post)-1);
        let n = (high >> 1)+1;
        let base = ((2+(high & 1)) << n)-4;
        dist = ((base+take(r.bits,n)) << r.post)+low+r.direct+1;
    }
    if r.bits.short || dist <= 0 { return false; }
    if !r.implicit { r.groups[2].left -= 1; }
    if dist > r.history.len {
        r.transformed.clear();
        if !word(r.length,dist-r.history.len-1,r.transformed) || r.transformed.len > r.remaining { return false; }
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

// Commit a switch independently so a short following symbol never double
// consumes its type or length code. Only completed productions change output.
fn step(r: Reader&, dst: u8[:], at: i64&) -> bool {
    if r.phase == PLAIN || r.phase == SKIP {
        if r.remaining > 0 {
            let n = take(r.bits,8);
            if r.bits.short { return false; }
            if r.phase == SKIP { r.remaining -= 1; }
            else { emit(r,dst,at,n as u8); }
            return true;
        }
    } else if r.phase < COMMAND {
        return header(r);
    } else if r.remaining > 0 {
        if r.phase == COMMAND {
            if r.groups[1].left == 0 { return switch_block(r.bits,r.groups[1]); }
            return command(r);
        }
        if r.phase == INSERT {
            if r.insert == 0 { r.phase = DISTANCE; return true; }
            if r.groups[0].left == 0 { return switch_block(r.bits,r.groups[0]); }
            let group_id = r.groups[0].current;
            let ctx = context(r.modes[group_id],back(r,1),back(r,2));
            let id = r.maps[group_id*64+ctx];
            let lit = symbol(r.bits,r.trees[id]);
            if r.bits.short { return false; }
            emit(r,dst,at,lit as u8);
            r.groups[0].left -= 1;
            r.insert -= 1;
            return true;
        }
        if r.phase == DISTANCE {
            if !r.implicit && r.groups[2].left == 0 { return switch_block(r.bits,r.groups[2]); }
            return distance(r);
        }
        if r.phase == WORD {
            while at < dst.len && r.at < r.transformed.len {
                emit(r,dst,at,r.transformed[r.at]); r.at += 1;
            }
            if r.at == r.transformed.len { r.phase = COMMAND; }
        } else {
            while at < dst.len && r.length > 0 {
                let byte = back(r,r.distance);
                emit(r,dst,at,byte);
                r.length -= 1;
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

fn refill(b: Input&, src: const u8[:]) -> i64 {
    let drop = b.bit >> 3;
    let keep = b.bytes.len-drop;
    if drop > 0 {
        for i in keep { b.bytes[i] = b.bytes[i+drop]; }
        b.bytes.resize(keep);
        b.bit &= 7;
    }
    let n = min(src.len,8192-keep);
    b.bytes.append(src[..n]);
    b.short = false;
    return n;
}
