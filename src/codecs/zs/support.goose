// Adapted from kaitk/goose-compress under MIT. See THIRD_PARTY.md.
namespace codeczs;

import std;
import binary;

let STAGE = 512;

inline fn log2(d: i64) -> i64 {
    return if d <= 1 { 0 } else { (63 - clz(d as u64)) as i64 };
}

let LOG2 = log2_tab();

fn log2_tab() -> i64[256] {
    var t: i64[256] = [0; 256];
    for i in 2..256 { t[i] = t[i >> 1] + 1; }
    return t;
}

inline fn load32(s: const u8[:], i: i64) -> u32 {
    return binary::u32le(s, i);
}

inline fn load64(s: const u8[:], i: i64) -> u64 {
    return binary::u64le(s, i);
}

inline fn put_le64(b: u8[:], v: u64) {
    b[0] = v as! u8;
    b[1] = (v >> 8) as! u8;
    b[2] = (v >> 16) as! u8;
    b[3] = (v >> 24) as! u8;
    b[4] = (v >> 32) as! u8;
    b[5] = (v >> 40) as! u8;
    b[6] = (v >> 48) as! u8;
    b[7] = (v >> 56) as! u8;
}

inline fn put_le16(out: u8[>..]&, v: u16) {
    out.push(v as! u8);
    out.push((v >> 8) as! u8);
}

inline fn put_le32(out: u8[>..]&, v: u32) {
    out.push(v as! u8);
    out.push((v >> 8) as! u8);
    out.push((v >> 16) as! u8);
    out.push((v >> 24) as! u8);
}

// XXH64 with seed 0, as zstd's content checksum (RFC 8878 §3.1.1), kept across
// calls: 32-byte stripes in four lanes, and the bytes of a partial stripe held.
const XXH_P1: u64 = 0x9E3779B185EBCA87;
const XXH_P2: u64 = 0xC2B2AE3D27D4EB4F;
const XXH_P3: u64 = 0x165667B19E3779F9;
const XXH_P4: u64 = 0x85EBCA77C2B2AE63;
const XXH_P5: u64 = 0x27D4EB2F165667C5;

struct Xxh64 {
    v1: u64 = XXH_P1 + XXH_P2,
    v2: u64 = XXH_P2,
    v3: u64 = 0,
    v4: u64 = 0 - XXH_P1,
    total: u64 = 0,
    nbuf: i64 = 0,
    buf: u8[32] = [0; 32],
}

inline fn xxh64_reset(x: Xxh64&) {
    x.v1 = XXH_P1 + XXH_P2;
    x.v2 = XXH_P2;
    x.v3 = 0;
    x.v4 = 0 - XXH_P1;
    x.total = 0;
    x.nbuf = 0;
}

inline fn rotl64(v: u64, r: u64) -> u64 {
    return (v << r) | (v >> (64 - r));
}

inline fn xxh64_round(acc: u64, v: u64) -> u64 {
    return rotl64(acc + v * XXH_P2, 31) * XXH_P1;
}

fn xxh64_update(x: Xxh64&, data: const u8[:]) {
    x.total += data.len as! u64;
    var at = 0;
    if x.nbuf > 0 {
        at = min(32 - x.nbuf, data.len);
        x.buf[x.nbuf..x.nbuf + at].move_from(data[..at]);
        x.nbuf += at;
        guard x.nbuf == 32 else { return; }
        let b = x.buf;
        xxh64_stripes(x, b);
        x.nbuf = 0;
    }
    let whole = (data.len - at) & ~31;
    if whole > 0 {
        xxh64_stripes(x, data[at..at + whole]);
        at += whole;
    }
    let rem = data.len - at;
    if rem > 0 {
        x.buf[..rem].move_from(data[at..]);
    }
    x.nbuf = rem;
}

fn xxh64_stripes(x: Xxh64&, data: const u8[:]) {
    var v1 = x.v1;
    var v2 = x.v2;
    var v3 = x.v3;
    var v4 = x.v4;
    let dlen = data.len;
    var i: i64 = 0;
    // Direct indexed 64-bit loads avoid per-lane subslice temporaries so
    // v1..v4 remain pinned in registers across the entire loop.
    while i + 32 <= dlen {
        let k1 = (data[i] as u64) | ((data[i + 1] as u64) << 8) | ((data[i + 2] as u64) << 16) | ((data[i + 3] as u64) << 24)
            | ((data[i + 4] as u64) << 32) | ((data[i + 5] as u64) << 40) | ((data[i + 6] as u64) << 48) | ((data[i + 7] as u64) << 56);
        let t1 = v1 + k1 * XXH_P2; v1 = ((t1 << 31) | (t1 >> 33)) * XXH_P1;
        let k2 = (data[i + 8] as u64) | ((data[i + 9] as u64) << 8) | ((data[i + 10] as u64) << 16) | ((data[i + 11] as u64) << 24)
            | ((data[i + 12] as u64) << 32) | ((data[i + 13] as u64) << 40) | ((data[i + 14] as u64) << 48) | ((data[i + 15] as u64) << 56);
        let t2 = v2 + k2 * XXH_P2; v2 = ((t2 << 31) | (t2 >> 33)) * XXH_P1;
        let k3 = (data[i + 16] as u64) | ((data[i + 17] as u64) << 8) | ((data[i + 18] as u64) << 16) | ((data[i + 19] as u64) << 24)
            | ((data[i + 20] as u64) << 32) | ((data[i + 21] as u64) << 40) | ((data[i + 22] as u64) << 48) | ((data[i + 23] as u64) << 56);
        let t3 = v3 + k3 * XXH_P2; v3 = ((t3 << 31) | (t3 >> 33)) * XXH_P1;
        let k4 = (data[i + 24] as u64) | ((data[i + 25] as u64) << 8) | ((data[i + 26] as u64) << 16) | ((data[i + 27] as u64) << 24)
            | ((data[i + 28] as u64) << 32) | ((data[i + 29] as u64) << 40) | ((data[i + 30] as u64) << 48) | ((data[i + 31] as u64) << 56);
        let t4 = v4 + k4 * XXH_P2; v4 = ((t4 << 31) | (t4 >> 33)) * XXH_P1;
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
        m = (m ^ xxh64_round(0, x.v1)) * XXH_P1 + XXH_P4;
        m = (m ^ xxh64_round(0, x.v2)) * XXH_P1 + XXH_P4;
        m = (m ^ xxh64_round(0, x.v3)) * XXH_P1 + XXH_P4;
        m = (m ^ xxh64_round(0, x.v4)) * XXH_P1 + XXH_P4;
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
        h ^= (load32(rest, i) as u64) * XXH_P1;
        h = rotl64(h, 23) * XXH_P2 + XXH_P3;
        i += 4;
    }
    for b in rest[i..] {
        h ^= (b as u64) * XXH_P5;
        h = rotl64(h, 11) * XXH_P1;
    }
    h ^= h >> 33;
    h *= XXH_P2;
    h ^= h >> 29;
    h *= XXH_P3;
    h ^= h >> 32;
    return h;
}

fn xxh64(data: const u8[:]) -> u64 {
    var x = Xxh64 { .. };
    xxh64_update(x, data);
    return xxh64_digest(x);
}
