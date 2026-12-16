namespace brread;

import std;

// RFC 7932 sections 2 and 3. Cursor failures remain local to one grammar
// production. The caller rolls back at most two trees on fragmented input.
struct Input {
    bytes: u8[..8192] = [],
    bit: i64 = 0,
    short: bool = false,
}

inline fn take(b: Input&, n: i64) -> i64 {
    if b.bit+n > b.bytes.len*8 { b.short = true; return 0; }
    var count = n;
    var bits: i64 = 0;
    while count > 0 {
        let offset = b.bit & 7;
        let size = min(8-offset, count);
        bits |= (((b.bytes[b.bit >> 3] as i64) >> offset) & ((1 << size)-1)) << (n-count);
        count -= size;
        b.bit += size;
    }
    return bits;
}

fn align_zero(b: Input&) -> bool { take(b, (8-(b.bit & 7)) & 7) == 0 }

fn count_code(b: Input&) -> i64 {
    if take(b,1) == 0 { return 1; }
    let n = take(b,3);
    return 1 + (1 << n) + take(b,n);
}

struct Tree {
    count: i64[16] = [0; 16],
    symbols: u16[704] = [0; 704],
    single: i64 = -1,
}

fn build(t: Tree&, lengths: const u8[:], allow_single: bool) -> bool {
    t.single = -1;
    for i in 16 { t.count[i] = 0; }
    var num: i64 = 0;
    var last: i64 = 0;
    for n,i in lengths {
        if n == 0 { continue; }
        t.count[n] += 1;
        num += 1;
        last = i;
    }
    if num == 1 && allow_single { t.single = last; return true; }
    var space: i64 = 1;
    var start: i64[16] = [0; 16];
    for i in 1..16 {
        space = 2*space - t.count[i];
        if space < 0 { return false; }
        start[i] = start[i-1] + t.count[i-1];
    }
    if space != 0 { return false; }
    for n,i in lengths {
        if n != 0 { t.symbols[start[n]] = i as u16; start[n] += 1; }
    }
    return true;
}

fn symbol(b: Input&, t: const Tree&) -> i64 {
    if t.single >= 0 { return t.single; }
    var code: i64 = 0;
    var index: i64 = 0;
    for i in 1..16 {
        code = (code << 1) | take(b,1);
        if code < t.count[i] { return t.symbols[index+code]; }
        code -= t.count[i];
        index += t.count[i];
    }
    b.short = true;
    return 0;
}

let ORDER: i64[18] = [1,2,3,4,0,5,17,6,16,7,8,9,10,11,12,13,14,15];

fn code_length(b: Input&) -> i64 {
    let a = take(b,2);
    if a == 0 { return 0; }
    if a == 1 { return 4; }
    if a == 2 { return 3; }
    if take(b,1) == 0 { return 2; }
    return 1+4*take(b,1);
}

fn tree(b: Input&, t: Tree&, alphabet: i64) -> bool {
    var lengths: u8[704] = [0; 704];
    let skip = take(b,2);
    if skip == 1 {
        let n = take(b,2)+1;
        var width: i64 = 0;
        while (1 << width) < alphabet { width += 1; }
        var ids: i64[4] = [0; 4];
        for i in n {
            let id = take(b,width);
            if id >= alphabet || lengths[id] != 0 { return false; }
            ids[i] = id;
            lengths[id] = 1;
        }
        if n == 3 { lengths[ids[1]] = 2; lengths[ids[2]] = 2; }
        if n == 4 {
            if take(b,1) == 0 { for i in 4 { lengths[ids[i]] = 2; } }
            else { lengths[ids[1]] = 2; lengths[ids[2]] = 3; lengths[ids[3]] = 3; }
        }
        return !b.short && build(t,lengths[..alphabet],true);
    }

    var pre: u8[18] = [0; 18];
    var left: i64 = 32;
    for i in skip..18 {
        let n = code_length(b);
        if b.short { return false; }
        pre[ORDER[i]] = n as u8;
        if n > 0 { left -= 32 >> n; }
        if left <= 0 { break; }
    }
    var codes = Tree {};
    if !build(codes,pre,true) { return false; }
    left = 32768;
    var pos: i64 = 0;
    var previous: i64 = 8;
    var repeated: i64 = -1;
    var run: i64 = 0;
    while pos < alphabet && left > 0 {
        let sym = symbol(b,codes);
        if b.short { return false; }
        var n = sym;
        var count: i64 = 1;
        if sym < 16 {
            run = 0;
            if n != 0 { previous = n; }
        } else {
            n = if sym == 16 { previous } else { 0 };
            if n != repeated { run = 0; repeated = n; }
            let extra = sym-14;
            let old = run;
            if run != 0 { run = (run-2) << extra; }
            run += 3+take(b,extra);
            count = run-old;
        }
        if count > alphabet-pos || b.short { return false; }
        if n > 0 {
            left -= count*(32768 >> n);
            if left < 0 { return false; }
            for i in count { lengths[pos+i] = n as u8; }
        }
        pos += count;
    }
    return left == 0 && build(t,lengths[..alphabet],false);
}
