// Modified from SorinS/goose-compress (Apache-2.0), see THIRD_PARTY.md.
// Only the error code, checksums and Huffman helpers used by the writers.
namespace codecdf;

import std;
import binary;

let ERR_ARGUMENT: i64 = -9;     // a bad argument: a level out of range, a call out of order

// --- CRC-32 (IEEE 802.3, reflected, as gzip, zip and PNG use it) -----------
// Canonical 256-entry IEEE 802.3 table. Direct x64 AOT recognizes this loop
// and dispatches to runtime-guarded 4-way PCLMULQDQ folding on x86-64 CPUs
// with PCLMULQDQ, falling back cleanly to the scalar table loop otherwise.

fn crc32_table() -> u32[256] {
    var base: u32[256] = [0; 256];
    for n in 256 {
        var c = n as! u32;
        for _ in 8 { c = if (c & 1) != 0 { 0xedb88320 ^ (c >> 1) } else { c >> 1 }; }
        base[n] = c;
    }
    return base;
}

let CRC0: u32[256] = crc32_table();

// The CRC-32 of crc's data followed by p: crc32_update(0, a ++ b) ==
// crc32_update(crc32_update(0, a), b). Start from 0.
fn crc32_update(crc: u32, p: const u8[:]) -> u32 {
    var c = crc ^ 0xffffffff;
    for b in p {
        c = CRC0[(c as! u8) ^ b] ^ (c >> 8);
    }
    return c ^ 0xffffffff;
}

// --- Adler-32 (RFC 1950) ---------------------------------------------------

// The Adler-32 of adler's data followed by p. Start from 1.
fn adler32_update(adler: u32, p: const u8[:]) -> u32 {
    var s1: u64 = adler & 0xffff;
    var s2: u64 = adler >> 16;
    var i: i64 = 0;
    let n = p.len;
    while i < n {
        var end = i + 65520;
        if end > n { end = n; }
        while i + 8 <= end {
            let s = p[i..i + 8];
            assert(s.len == 8);
            s1 += s[0] as u64; s2 += s1;
            s1 += s[1] as u64; s2 += s1;
            s1 += s[2] as u64; s2 += s1;
            s1 += s[3] as u64; s2 += s1;
            s1 += s[4] as u64; s2 += s1;
            s1 += s[5] as u64; s2 += s1;
            s1 += s[6] as u64; s2 += s1;
            s1 += s[7] as u64; s2 += s1;
            i += 8;
        }
        while i < end {
            s1 += p[i] as u64;
            s2 += s1;
            i++;
        }
        s1 %= 65521;
        s2 %= 65521;
    }
    return ((s2 << 16) | s1) as! u32;
}

fn make_rev8() -> u8[256] {
    var t: u8[256] = [0; 256];
    for i in 256 {
        var r: i64 = 0;
        var c = i;
        for _ in 8 {
            r = (r << 1) | (c & 1);
            c >>= 1;
        }
        t[i] = r as! u8;
    }
    return t;
}

let REV8: u8[256] = make_rev8();
let REV5: u8[32] = [0, 16, 8, 24, 4, 20, 12, 28, 2, 18, 10, 26, 6, 22, 14, 30,
                    1, 17, 9, 25, 5, 21, 13, 29, 3, 19, 11, 27, 7, 23, 15, 31];

inline fn reverse_bits(code: i64, len: i64) -> i64 {
    let rev16 = ((REV8[(code & 0xff) as! u8] as i64) << 8) | (REV8[((code >> 8) & 0xff) as! u8] as i64);
    return rev16 >> (16 - len);
}

let LEN_BASE: u16[29] = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258];
let LEN_EXTRA: u8[29] = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0];
let DIST_BASE: u16[30] = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073,
                          4097, 6145, 8193, 12289, 16385, 24577];
let DIST_EXTRA: u8[30] = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13];
let CODE_ORDER: u8[19] = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15];

inline fn put_le16(out: u8[>..]&, v: u64) {
    out.push((v & 0xff) as! u8);
    out.push(((v >> 8) & 0xff) as! u8);
}
