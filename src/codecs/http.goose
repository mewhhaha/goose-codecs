namespace codecs;

import std;
import codecs.stream;
import codecs.brotli;

// HTTP content codings available to the negotiator. Raw DEFLATE is only
// meaningful to a container such as ZIP. Codec 2 (zstd) remains unavailable.
fn http_available(kind: i64) -> bool { kind == BR || kind == GZIP || kind == ZLIB }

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
        let rc = push(state, input[at..at+n], scratch);
        if rc != 0 { return rc; }
        at += n;
        if at == input.len {
            let end_rc = if final { finish(state, scratch) } else { flush(state, scratch) };
            if end_rc != 0 { return end_rc; }
        }
        if scratch.len > dst.len-wrote { return -1; }
        dst[wrote..wrote+scratch.len].move_from(scratch);
        wrote += scratch.len;
        if at == input.len { return wrote; }
    }
}
