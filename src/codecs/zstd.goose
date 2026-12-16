namespace codecs;

import codecs.stream;
import codecs.zs.zstd;

const ZSTD: i64 = 2;

// 128 KiB history, one pending block and bounded entropy tables. The
// default matches DD's requested level. Level 2 uses the double-fast matcher.
struct Zstd {
    writer: codeczs::ZstdEncoder,
    valid: bool,
}

fn zstd(level: i64 = 2) -> Zstd {
    let valid = level >= 1 && level <= 3;
    return Zstd { codeczs::zstd_encoder(if valid { level } else { 2 }), valid };
}

fn push(e: Zstd&, data: const u8[:], out: u8[>..]&) -> i64 {
    if !e.valid || e.writer.finished { return INVALID; }
    codeczs::write(e.writer, data, out);
    return 0;
}

fn flush(e: Zstd&, out: u8[>..]&) -> i64 {
    if !e.valid || e.writer.finished { return INVALID; }
    codeczs::flush(e.writer, out);
    return 0;
}

fn finish(e: Zstd&, out: u8[>..]&) -> i64 {
    if !e.valid { return INVALID; }
    if !e.writer.finished { codeczs::finish(e.writer, out); }
    return 0;
}
