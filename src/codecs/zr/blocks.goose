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
    lit: u8[>..] = [],
    huff: Huffman = Huffman {},
    ll: Fse = Fse {},
    of: Fse = Fse {},
    ml: Fse = Fse {},
}

fn read_literals(d: Reader&, data: const u8[:]) -> i64 {
    if data.len == 0 { return -1; }
    let first = data[0] as i64;
    let kind = first&3;
    let format_code = (first>>2)&3;
    if kind < 2 {
        let n = if (format_code&1) == 0 { 1 } else if format_code == 1 { 2 } else { 3 };
        if n > data.len { return -1; }
        let size = little(data[..n]) >> (if n == 1 { 3 } else { 4 });
        if size > d.limit { return -1; }
        d.lit.clear();
        if kind == 1 {
            if n == data.len { return -1; }
            d.lit.resize(size,data[n]);
            return n+1;
        }
        if n+size > data.len { return -1; }
        d.lit.append(data[n..n+size]);
        return n+size;
    }
    let n = max(3,format_code+2);
    if n > data.len { return -1; }
    let width = 4*n-2;
    let header = little(data[..n])>>4;
    let size = header&((1<<width)-1);
    let end = n+(header>>width);
    if size > d.limit || end > data.len { return -1; }
    var at = n;
    if kind == 2 {
        let used = read_tree(d.huff,data[at..end]);
        if used < 0 { return -1; }
        at += used;
    }
    d.lit.resize(size,0);
    if format_code == 0 {
        if !literals(d.huff,data[at..end],d.lit[..]) { return -1; }
    } else {
        let step = (size+3)/4;
        if at+6 > end || step*3 > size { return -1; }
        let jump = at;
        at += 6;
        for i in 4 {
            let stop = if i == 3 { end } else { at+little(data[jump+2*i..jump+2*i+2]) };
            if stop > end || !literals(d.huff,data[at..stop],d.lit[i*step..min(size,(i+1)*step)]) { return -1; }
            at = stop;
        }
    }
    return end;
}

fn table(f: Fse&, mode: i64, data: const u8[:], at: i64&, norm: const i64[:],
         log: i64, symbols: i64, max_log: i64) -> bool {
    if mode == 0 { return spread(f,norm,log); }
    if mode == 3 { return f.log >= 0; }
    if at >= data.len { return false; }
    if mode == 1 {
        let s = data[at] as i64;
        if s >= symbols { return false; }
        f.slots[0] = Entry { s,0,0 };
        f.log = 0;
        at += 1;
        return true;
    }
    let n = read_fse(f,data[at..],symbols,max_log);
    if n < 1 { return false; }
    at += n;
    return true;
}

fn distance(d: Reader&, code: i64, empty: bool) -> i64 {
    var value = code-3;
    if code <= 3 {
        let which = code+(if empty { 1 } else { 0 });
        if which == 1 { return d.recent[0]; }
        value = if which == 4 { d.recent[0]-1 } else { d.recent[which-1] };
        if which != 2 { d.recent[2] = d.recent[1]; }
    } else { d.recent[2] = d.recent[1]; }
    d.recent[1] = d.recent[0];
    d.recent[0] = value;
    return value;
}

// The caller validates the offset and the complete output span first.
// Consume a wrapped history prefix, then seed one period in the current
// block. Double the initialized suffix to expand overlapping matches.
// Every copy reads only bytes already reconstructed.
fn match_bytes(d: Reader&, off: i64, len: i64) {
    let start = d.plain.len;
    let end = start+len;
    d.plain.resize(end,0);
    var at = start;
    if off > start {
        let n = min(off-start,len);
        var pos = d.head+start-off;
        if pos < 0 { pos += d.history.len; }
        let first = min(n,d.history.len-pos);
        copy_from(d.plain[at..at+first],d.history[pos..pos+first]);
        at += first;
        if n > first {
            copy_from(d.plain[at..at+n-first],d.history[..n-first]);
            at += n-first;
        }
    }
    if at == end { return; }
    let src = at-off;
    while at < end {
        let n = min(end-at,at-src);
        copy_from(d.plain[at..at+n],d.plain[src..src+n]);
        at += n;
    }
}

fn compressed(d: Reader&, data: const u8[:]) -> bool {
    var at = read_literals(d,data);
    if at < 0 || at >= data.len { return false; }
    var count = data[at] as i64;
    at += 1;
    if count == 0 {
        if at != data.len { return false; }
        d.plain.append(d.lit);
        return true;
    }
    if count == 255 {
        if at+2 > data.len { return false; }
        count = little(data[at..at+2])+32512;
        at += 2;
    } else if count >= 128 {
        if at == data.len { return false; }
        count = (count-128)*256+data[at];
        at += 1;
    }
    if count < 1 || at >= data.len || count*3+d.lit.len > d.limit { return false; }
    let flags = data[at] as i64;
    at += 1;
    if (flags&3) != 0 ||
       !table(d.ll,flags>>6,data,at,codeczs::LL_NORM,6,36,9) ||
       !table(d.of,(flags>>4)&3,data,at,codeczs::OF_NORM,5,32,8) ||
       !table(d.ml,(flags>>2)&3,data,at,codeczs::ML_NORM,6,53,9) { return false; }
    var b = reverse(data[at..]);
    var ls = pop(b,d.ll.log);
    var os = pop(b,d.of.log);
    var ms = pop(b,d.ml.log);
    var lit_at: i64 = 0;
    for i in count {
        let l = d.ll.slots[ls];
        let o = d.of.slots[os];
        let m = d.ml.slots[ms];
        let code = (1<<o.symbol)+pop(b,o.symbol);
        let len = codeczs::ML_BASE[m.symbol]+pop(b,codeczs::ML_BITS[m.symbol]);
        let n = codeczs::LL_BASE[l.symbol]+pop(b,codeczs::LL_BITS[l.symbol]);
        if i+1 < count {
            ls = l.base+pop(b,l.width);
            ms = m.base+pop(b,m.width);
            os = o.base+pop(b,o.width);
        }
        if b.bad || n+lit_at > d.lit.len || d.plain.len+n+len > d.limit { return false; }
        d.plain.append(d.lit[lit_at..lit_at+n]);
        lit_at += n;
        let off = distance(d,code,n==0);
        if off < 1 || off > d.window || off > d.history.len+d.plain.len { return false; }
        match_bytes(d,off,len);
    }
    if b.pos != 0 || d.plain.len+d.lit.len-lit_at > d.limit { return false; }
    d.plain.append(d.lit[lit_at..]);
    return true;
}

fn remember(d: Reader&) {
    let n = min(d.window-d.history.len,d.plain.len);
    d.history.append(d.plain[..n]);
    let more = d.plain.len-n;
    if more == 0 { return; }
    let first = min(more,d.window-d.head);
    copy_from(d.history[d.head..d.head+first],d.plain[n..n+first]);
    if first < more { copy_from(d.history[..more-first],d.plain[n+first..]); }
    d.head = (d.head+more)%d.window;
}
