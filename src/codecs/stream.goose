namespace codecs;

import std;
import binary;
import codecs.deflate;
import codecs.support;

// One match history per stream, independent of the wire framing.
const RAW: i64 = 0;
const GZIP: i64 = 3;
const ZLIB: i64 = 4;
const INVALID: i64 = -9;

struct Encoder {
    kind: i64,
    writer: codecdf::Deflate,
    checksum: u32,
    started: bool = false,
    finished: bool = false,
}

inline fn encoder(kind: i64, level: i64 = 2) -> Encoder {
    let l = if level == codecdf::DEFAULT_COMPRESSION { 6 } else { level };
    let valid = l >= codecdf::HUFFMAN_ONLY && l <= codecdf::BEST_COMPRESSION;
    let index = if valid && l > 0 { l } else { 0 };
    return Encoder {
        kind: kind,
        writer: codecdf::Deflate {
            level: l, good: codecdf::DF_GOOD[index], lazy: codecdf::DF_LAZY[index],
            nice: codecdf::DF_NICE[index], chain: codecdf::DF_CHAIN[index],
            max_dist: codecdf::DF_MAX_DIST, state: if valid { codecdf::DW_OPEN } else { codecdf::DW_FAILED },
            err: if valid { 0 } else { codecdf::ERR_ARGUMENT }, bw: codecdf::bit_writer(),
            strstart: 0, lookahead: 0, block_start: 0, block_bytes: 0,
            match_length: 2, match_start: 0, prev_length: 2, prev_match: 0, match_available: false,
            total_in: 0, ntok: 0, lit_freq: [0; 286], dist_freq: [0; 30], tokens: [0; 16384],
            dict: [], chain_base: codecdf::DF_WSIZE, head: [0; 32768], prev: [0; 32768], window: [0; 65536],
        },
        checksum: if kind == ZLIB { 1 } else { 0 },
    };
}

fn begin(e: Encoder&, out: u8[>..]&) -> bool {
    if e.finished || e.writer.err != 0 { return false; }
    if e.started { return true; }
    let level = e.writer.level;
    if e.kind == GZIP {
        // No optional fields, timestamp zero, OS unknown.
        let xfl: u8 = if level == 9 { 2 } else if level == 1 { 4 } else { 0 };
        out.append([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, xfl, 255]);
    } else if e.kind == ZLIB {
        // CM=8, CINFO=7. Precomputed FCHECK for each of the four FLEVELs.
        out.push(0x78);
        out.push(if level <= 1 { 0x01 } else if level <= 5 { 0x5e } else if level == 6 { 0x9c } else { 0xda });
    } else if e.kind != RAW { return false; }
    e.started = true;
    return true;
}

fn push(e: Encoder&, data: const u8[:], out: u8[>..]&) -> i64 {
    if !begin(e, out) { return INVALID; }
    if e.kind == GZIP { e.checksum = codecdf::crc32_update(e.checksum, data); }
    if e.kind == ZLIB { e.checksum = codecdf::adler32_update(e.checksum, data); }
    return codecdf::deflate_write(e.writer, data, out);
}

fn flush(e: Encoder&, out: u8[>..]&) -> i64 {
    if !begin(e, out) { return INVALID; }
    return codecdf::deflate_flush(e.writer, out);
}

fn finish(e: Encoder&, out: u8[>..]&) -> i64 {
    if e.finished { return 0; }
    if !begin(e, out) { return INVALID; }
    let rc = codecdf::deflate_close(e.writer, out);
    if rc != 0 { return rc; }
    if e.kind == GZIP {
        binary::write_u32le(out, e.checksum);
        binary::write_u32le(out, e.writer.total_in as! u32);
    } else if e.kind == ZLIB {
        binary::write_u32be(out, e.checksum);
    }
    e.finished = true;
    return 0;
}

// The HTTP owner creates only level-two writers without dictionaries.
// Reuse that allocation in place. Clear all payload storage before
// admitting a new stream, including when the old writer was cancelled.
fn restart_http(e: Encoder&, kind: i64) {
    assert(e.writer.level == 2 && e.writer.dict.len == 0);
    codecdf::deflate_reset(e.writer);
    e.writer.match_start = 0;
    e.writer.prev_match = 0;
    e.writer.window = [0; 65536];
    e.writer.tokens = [0; 16384];
    e.writer.prev = [0; 32768];
    e.kind = kind;
    e.started = false;
    e.finished = false;
    e.checksum = if kind == ZLIB { 1 } else { 0 };
}
