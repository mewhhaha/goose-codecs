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

let ZERO_ZSTD: Zstd = Zstd {
    writer: codeczs::ZERO_ZSTD_ENCODER,
    valid: true,
};

inline fn zstd(level: i64 = 2) -> Zstd {
    let valid = level >= 1 && level <= 3;
    var z = ZERO_ZSTD;
    z.writer.level = if valid { level } else { 2 };
    z.valid = valid;
    return z;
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
