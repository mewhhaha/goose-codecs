// RFC 8878 section 4. Algorithms informed by Go internal/zstd. See THIRD_PARTY.md.
namespace zsread;
import std;

fn little(data: const u8[:]) -> i64 {
    var n: i64 = 0;
    for b,i in data { n |= (b as i64) << (8*i); }
    return n;
}

// Positions count remaining bits when reading the reverse streams, or
// consumed bits in the forward normalized-count header.
struct Bits {
    data: const u8[:],
    pos: i64 = 0,
    bad: bool = false,
}

fn reverse(data: const u8[:]) -> Bits {
    var b = Bits { data: data, .. };
    if data.len == 0 || data[data.len-1] == 0 { b.bad = true; return b; }
    b.pos = 8*data.len-1;
    while ((data[data.len-1] as i64) >> (b.pos&7)) == 0 { b.pos -= 1; }
    return b;
}

inline fn extract(b: const Bits&, start: i64, n: i64) -> i64 {
    if n == 0 { return 0; }
    let i = start >> 3;
    let off = start & 7;
    var value = b.data[i] as i64;
    if off+n > 8 { value |= (b.data[i+1] as i64)<<8; }
    if off+n > 16 { value |= (b.data[i+2] as i64)<<16; }
    if off+n > 24 { value |= (b.data[i+3] as i64)<<24; }
    if off+n > 32 { value |= (b.data[i+4] as i64)<<32; }
    return (value >> off) & ((1<<n)-1);
}

inline fn pop(b: Bits&, n: i64) -> i64 {
    if n > b.pos { b.bad = true; return 0; }
    b.pos -= n;
    return extract(b,b.pos,n);
}

fn forward(b: Bits&, n: i64) -> i64 {
    if b.pos+n > b.data.len*8 { b.bad = true; return 0; }
    b.pos += n;
    return extract(b,b.pos-n,n);
}

struct Entry { symbol: i64 = 0, width: i64 = 0, base: i64 = 0 }
struct Fse {
    log: i64 = -1,
    slots: Entry[512] = [Entry {};512],
}

fn spread(t: Fse&, norm: const i64[:], log: i64) -> bool {
    let size = 1<<log;
    let stride = (size>>1)+(size>>3)+3;
    var tail = size;
    var next: i64[256] = [0;256];
    var sum: i64 = 0;
    for p,s in norm {
        sum += abs(p);
        if sum > size { return false; }
        next[s] = abs(p);
        if p == -1 { tail -= 1; t.slots[tail].symbol = s; }
    }
    if sum != size { return false; }
    var pos: i64 = 0;
    for p,s in norm {
        if p <= 0 { continue; }
        for i in p {
            t.slots[pos].symbol = s;
            loop {
                pos = (pos+stride)&(size-1);
                if pos < tail { break; }
            }
        }
    }
    for i in size {
        let s = t.slots[i].symbol;
        var value = next[s];
        if value == 0 { return false; }
        next[s] += 1;
        var width: i64 = 0;
        while value < size { value <<= 1; width += 1; }
        t.slots[i] = Entry { s,width,value-size };
    }
    t.log = log;
    return true;
}

// Return the byte offset of the first byte following the FSE description.
fn read_fse(t: Fse&, data: const u8[:], symbols: i64, max_log: i64) -> i64 {
    var b = Bits { data: data, .. };
    let log = forward(b,4)+5;
    if log > max_log { return -1; }
    var norm: i64[256] = [0;256];
    var left = 1<<log;
    var width = log;
    var i: i64 = 0;
    while left > 0 {
        if i >= symbols || b.bad { return -1; }
        while (1<<width) > left+1 { width -= 1; }
        let split = (2<<width)-2-left;
        var val = forward(b,width);
        if val >= split && forward(b,1) != 0 { val += (1<<width)-split; }
        norm[i] = val-1;
        left -= abs(norm[i]);
        i += 1;
        if val == 1 {
            loop {
                let run = forward(b,2);
                i += run;
                if run < 3 { break; }
            }
        }
    }
    if b.bad || left != 0 || !spread(t,norm[..i],log) { return -1; }
    return (b.pos+7)>>3;
}

struct Huffman {
    log: i64 = 0,
    symbol: u8[2048] = [0;2048],
    width: u8[2048] = [0;2048],
}

fn weight_stream(data: const u8[:], weights: u8[:]) -> i64 {
    var f = Fse {};
    let n = read_fse(f,data,12,6);
    if n <= 0 || n >= data.len { return -1; }
    var b = reverse(data[n..]);
    var first = pop(b,f.log);
    var second = pop(b,f.log);
    var count: i64 = 0;
    while count < 254 && !b.bad {
        let entry = f.slots[first];
        weights[count] = entry.symbol as! u8;
        count += 1;
        if entry.width > b.pos {
            weights[count] = f.slots[second].symbol as! u8;
            return count+1;
        }
        first = second;
        second = entry.base + pop(b,entry.width);
    }
    return -1;
}

fn read_tree(h: Huffman&, data: const u8[:]) -> i64 {
    if data.len < 2 { return -1; }
    var weights: u8[256] = [0;256];
    let hdr = data[0] as i64;
    var n: i64 = 0;
    var used: i64 = 1;
    if hdr >= 128 {
        n = hdr-127;
        used += (n+1)/2;
        if used > data.len { return -1; }
        for i in n {
            let v = data[1+i/2];
            weights[i] = if (i&1) == 0 { v>>4 } else { v&15 };
        }
    } else {
        used += hdr;
        if used > data.len { return -1; }
        n = weight_stream(data[1..used], weights);
        if n < 1 { return -1; }
    }
    var total: i64 = 0;
    var counts: i64[12] = [0;12];
    for w in weights[..n] {
        if w > 11 { return -1; }
        if w > 0 { total += 1<<((w as i64)-1); counts[w as i64] += 1; }
    }
    if total == 0 || total >= 2048 { return -1; }
    var log: i64 = 1;
    while (1<<log) <= total { log += 1; }
    let rest = (1<<log)-total;
    if (rest&(rest-1)) != 0 { return -1; }
    var last: i64 = 1;
    while (1<<(last-1)) < rest { last += 1; }
    weights[n] = last as! u8;
    counts[last] += 1;
    if counts[1] < 2 || (counts[1]&1) != 0 { return -1; }
    var base: i64 = 0;
    for w in 1..12 {
        let start = base;
        base += counts[w]<<(w-1);
        counts[w] = start;
    }
    for weight,s in weights[..n+1] {
        let w = weight as i64;
        if w == 0 { continue; }
        let start = counts[w];
        counts[w] += 1<<(w-1);
        for k in start..counts[w] {
            h.width[k] = (log+1-w) as! u8;
            h.symbol[k] = s as! u8;
        }
    }
    h.log = log;
    return used;
}

fn literals(h: const Huffman&, data: const u8[:], out: u8[:]) -> bool {
    var b = reverse(data);
    if b.bad || h.log == 0 { return false; }
    for i in out.len {
        let n = min(b.pos,h.log);
        let k = extract(b,b.pos-n,n)<<(h.log-n);
        b.pos -= h.width[k] as i64;
        if b.pos < 0 { return false; }
        out[i] = h.symbol[k];
    }
    return b.pos == 0;
}
