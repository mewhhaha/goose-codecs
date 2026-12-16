// Modified from SorinS/goose-compress (Apache-2.0), see THIRD_PARTY.md.
// Only the error code, checksums and Huffman helpers used by the writers.
namespace codecdf;

import std;

let ERR_ARGUMENT: i64 = -9;     // a bad argument: a level out of range, a call out of order

// --- CRC-32 (IEEE 802.3, reflected, as gzip, zip and PNG use it) -----------

fn crc32_make_table() -> u32[2048] {
    var t: u32[2048] = [0; 2048];
    for n in 256 {
        var c = n as! u32;
        for k in 8 { c = if (c & 1) != 0 { 0xedb88320 ^ (c >> 1) } else { c >> 1 }; }
        t[n] = c;
    }
    for n in 256 {
        var c = t[n];
        for k in 1..8 {
            c = t[c & 0xff] ^ (c >> 8);
            t[k * 256 + n] = c;
        }
    }
    return t;
}

// Eight tables of 256 (slicing by 8).
let CRC32_TABLE: u32[2048] = crc32_make_table();

// The CRC-32 of crc's data followed by p: crc32_update(0, a ++ b) ==
// crc32_update(crc32_update(0, a), b). Start from 0.
fn crc32_update(crc: u32, p: const u8[:]) -> u32 {
    var c = crc ^ 0xffffffff;
    var i = 0;
    let n = p.len;
    while i + 8 <= n {
        let a = c ^ (p[i] | (p[i + 1] as u32) << 8 | (p[i + 2] as u32) << 16 | (p[i + 3] as u32) << 24);
        c = CRC32_TABLE[1792 + (a & 0xff)] ^ CRC32_TABLE[1536 + ((a >> 8) & 0xff)]
          ^ CRC32_TABLE[1280 + ((a >> 16) & 0xff)] ^ CRC32_TABLE[1024 + (a >> 24)]
          ^ CRC32_TABLE[768 + (p[i + 4] as i64)] ^ CRC32_TABLE[512 + (p[i + 5] as i64)]
          ^ CRC32_TABLE[256 + (p[i + 6] as i64)] ^ CRC32_TABLE[p[i + 7]];
        i += 8;
    }
    while i < n {
        c = CRC32_TABLE[(c ^ p[i]) & 0xff] ^ (c >> 8);
        i++;
    }
    return c ^ 0xffffffff;
}

// --- Adler-32 (RFC 1950) ---------------------------------------------------

// The Adler-32 of adler's data followed by p. Start from 1.
fn adler32_update(adler: u32, p: const u8[:]) -> u32 {
    var s1: u64 = adler & 0xffff;
    var s2: u64 = adler >> 16;
    var i = 0;
    let n = p.len;
    while i < n {
        // 5552 bytes is the most that cannot overflow 32 bits before the
        // reduction (zlib's NMAX); 64-bit sums allow far more, but keep it.
        var end = i + 5552;
        if end > n { end = n; }
        while i < end {
            s1 += p[i];
            s2 += s1;
            i++;
        }
        s1 %= 65521;
        s2 %= 65521;
    }
    return ((s2 << 16) | s1) as! u32;
}

fn reverse_bits(code: i64, len: i64) -> i64 {
    var r: i64 = 0;
    var c = code;
    for k in len {
        r = (r << 1) | (c & 1);
        c >>= 1;
    }
    return r;
}

let LEN_BASE: u16[29] = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258];
let LEN_EXTRA: u8[29] = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0];
let DIST_BASE: u16[30] = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073,
                          4097, 6145, 8193, 12289, 16385, 24577];
let DIST_EXTRA: u8[30] = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13];
let CODE_ORDER: u8[19] = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15];

fn put_le16(out: u8[>..]&, v: u64) {
    out.push((v & 0xff) as! u8);
    out.push(((v >> 8) & 0xff) as! u8);
}
