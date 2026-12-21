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

let ZERO_ENCODER: Encoder = Encoder {
    kind: GZIP,
    writer: codecdf::ZERO_DEFLATE,
    checksum: 0,
    started: false,
    finished: false,
};

inline fn encoder(kind: i64, level: i64 = 2) -> Encoder {
    let l = if level == codecdf::DEFAULT_COMPRESSION { 6 } else { level };
    let valid = l >= codecdf::HUFFMAN_ONLY && l <= codecdf::BEST_COMPRESSION;
    let index = if valid && l > 0 { l } else { 0 };
    var e = ZERO_ENCODER;
    e.kind = kind;
    e.writer.level = l;
    e.writer.good = codecdf::DF_GOOD[index];
    e.writer.lazy = codecdf::DF_LAZY[index];
    e.writer.nice = codecdf::DF_NICE[index];
    e.writer.chain = codecdf::DF_CHAIN[index];
    e.writer.state = if valid { codecdf::DW_OPEN } else { codecdf::DW_FAILED };
    e.writer.err = if valid { 0 } else { codecdf::ERR_ARGUMENT };
    e.checksum = if kind == ZLIB { 1 } else { 0 };
    return e;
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
    e = encoder(kind, 2);
}
