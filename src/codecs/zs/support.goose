// Adapted from kaitk/goose-compress under MIT. See THIRD_PARTY.md.
namespace codeczs;

import std;

let STAGE = 4096;

// The base-2 logarithm of a distance, rounded down, from a table, as the
// length and distance codes are (docs/decisions.md).
fn log2(d: i64) -> i64 {
    return if d >= 256 { 8 + LOG2[(d >> 8) & 255] } else { LOG2[d & 255] };
}

let LOG2 = log2_tab();

fn log2_tab() -> i64[256] {
    var t: i64[256] = [0; 256];
    for i in 2..256 { t[i] = t[i >> 1] + 1; }
    return t;
}

inline fn load32(s: const u8[:], i: i64) -> u32 {
    let c = s[i..i + 4];
    return c[0] | (c[1] as u32) << 8 | (c[2] as u32) << 16 | (c[3] as u32) << 24;
}

fn put_le64(b: u8[:], v: u64) {
    b[0] = v as! u8;
    b[1] = (v >> 8) as! u8;
    b[2] = (v >> 16) as! u8;
    b[3] = (v >> 24) as! u8;
    b[4] = (v >> 32) as! u8;
    b[5] = (v >> 40) as! u8;
    b[6] = (v >> 48) as! u8;
    b[7] = (v >> 56) as! u8;
}

fn put_le16(out: u8[>..]&, v: u16) {
    out.push(v as! u8);
    out.push((v >> 8) as! u8);
}

fn put_le32(out: u8[>..]&, v: u32) {
    for i in 4 { out.push((v >> (8 * i)) as! u8); }
}

// XXH64 with seed 0, as zstd's content checksum (RFC 8878 §3.1.1), kept across
// calls: 32-byte stripes in four lanes, and the bytes of a partial stripe held.
let XXH_P1: u64 = 0x9E3779B185EBCA87;
let XXH_P2: u64 = 0xC2B2AE3D27D4EB4F;
let XXH_P3: u64 = 0x165667B19E3779F9;
let XXH_P4: u64 = 0x85EBCA77C2B2AE63;
let XXH_P5: u64 = 0x27D4EB2F165667C5;

struct Xxh64 {
    v1: u64 = XXH_P1 + XXH_P2,
    v2: u64 = XXH_P2,
    v3: u64 = 0,
    v4: u64 = 0 - XXH_P1,
    total: u64 = 0,
    nbuf: i64 = 0,
    buf: u8[32],
}

fn xxh64_reset(x: Xxh64&) {
    x.v1 = XXH_P1 + XXH_P2;
    x.v2 = XXH_P2;
    x.v3 = 0;
    x.v4 = 0 - XXH_P1;
    x.total = 0;
    x.nbuf = 0;
}

fn xxh64_update(x: Xxh64&, data: const u8[:]) {
    x.total += data.len as! u64;
    var at = 0;
    if x.nbuf > 0 {
        at = min(32 - x.nbuf, data.len);
        copy_from(x.buf[x.nbuf..x.nbuf + at], data[..at]);
        x.nbuf += at;
        guard x.nbuf == 32 else { return; }
        let b = x.buf;
        xxh64_stripes(x, b);
        x.nbuf = 0;
    }
    let whole = (data.len - at) & ~31;
    xxh64_stripes(x, data[at..at + whole]);
    at += whole;
    copy_from(x.buf[..data.len - at], data[at..]);
    x.nbuf = data.len - at;
}

// Takes data, a whole number of stripes, into the four lanes.
fn xxh64_stripes(x: Xxh64&, data: const u8[:]) {
    var v1 = x.v1;
    var v2 = x.v2;
    var v3 = x.v3;
    var v4 = x.v4;
    var i = 0;
    while i + 32 <= data.len {
        let s = data[i..i + 32];
        v1 = xxh64_round(v1, load64(s, 0));
        v2 = xxh64_round(v2, load64(s, 8));
        v3 = xxh64_round(v3, load64(s, 16));
        v4 = xxh64_round(v4, load64(s, 24));
        i += 32;
    }
    x.v1 = v1;
    x.v2 = v2;
    x.v3 = v3;
    x.v4 = v4;
}

fn xxh64_digest(x: const Xxh64&) -> u64 {
    var h = if x.total >= 32 {
        var m = rotl64(x.v1, 1) + rotl64(x.v2, 7) + rotl64(x.v3, 12) + rotl64(x.v4, 18);
        for v in [x.v1, x.v2, x.v3, x.v4] {
            m = (m ^ xxh64_round(0, v)) * XXH_P1 + XXH_P4;
        }
        m
    } else {
        x.v3 + XXH_P5
    };
    h += x.total;
    let rest = x.buf[..x.nbuf];
    var i = 0;
    while i + 8 <= rest.len {
        h ^= xxh64_round(0, load64(rest, i));
        h = rotl64(h, 27) * XXH_P1 + XXH_P4;
        i += 8;
    }
    if i + 4 <= rest.len {
        h ^= load32(rest, i) * XXH_P1;
        h = rotl64(h, 23) * XXH_P2 + XXH_P3;
        i += 4;
    }
    for b in rest[i..] {
        h ^= b * XXH_P5;
        h = rotl64(h, 11) * XXH_P1;
    }
    h ^= h >> 33;
    h *= XXH_P2;
    h ^= h >> 29;
    h *= XXH_P3;
    h ^= h >> 32;
    return h;
}

// XXH64 of data whole, with seed 0.
fn xxh64(data: const u8[:]) -> u64 {
    var x = Xxh64 { .. };
    xxh64_update(x, data);
    return xxh64_digest(x);
}

fn xxh64_round(acc: u64, v: u64) -> u64 {
    return rotl64(acc + v * XXH_P2, 31) * XXH_P1;
}

fn rotl64(v: u64, r: u64) -> u64 {
    return v << r | v >> (64 - r);
}

fn load64(s: const u8[:], i: i64) -> u64 {
    let c = s[i..i + 8];
    return c[0] | (c[1] as u64) << 8 | (c[2] as u64) << 16 | (c[3] as u64) << 24 |
           (c[4] as u64) << 32 | (c[5] as u64) << 40 | (c[6] as u64) << 48 |
           (c[7] as u64) << 56;
}
