namespace codecs;

import std;
import codecs.stream;
import codecs.brotli;
import codecs.zstd;

// HTTP content codings available to the negotiator. Raw DEFLATE is only
// meaningful to a container such as ZIP.
fn http_available(kind: i64) -> bool { kind == BR || kind == ZSTD || kind == GZIP || kind == ZLIB }

// Deliver one complete application chunk, with a sync point or stream end.
// Caller must discard the stream and dst on error. Keep scratch bounded even
// when the application supplies a large buffered body.
fn write_chunk<T>(state: T&, input: const u8[:], dst: u8[:], final: bool) -> i64 {
    var scratch: u8[>..] = [];
    var at: i64 = 0;
    var wrote: i64 = 0;
    loop {
        let n = min(input.len-at, 32768);
        scratch.clear();
        let rc = emit_piece(state,input[at..at+n],scratch,at+n == input.len,final);
        if rc != 0 { return rc; }
        at += n;
        if scratch.len > dst.len-wrote { return -1; }
        dst[wrote..wrote+scratch.len].move_from(scratch);
        wrote += scratch.len;
        if at == input.len { return wrote; }
    }
}

// A single bounded input step, shared by fixed and owned outputs.
fn emit_piece<T>(state: T&, input: const u8[:], out: u8[>..]&, last: bool, final: bool) -> i64 {
    let rc = push(state,input,out);
    if rc != 0 || !last { return rc; }
    return if final { finish(state,out) } else { flush(state,out) };
}
