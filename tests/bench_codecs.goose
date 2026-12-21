// Matched codec benchmark driver: pre-allocated output buffer and optional
// in-process warm iteration loop, mirroring tests/stock_codecs.c.
import std;
import os;
import binary;
import codecs.stream;
import codecs.decode;
import codecs.br.reader;
import codecs.br_decode;
import codecs.zs_read;
import codecs.zr.blocks;
import codecs.brotli;
import codecs.zstd;

const CHUNK: i64 = 32768;
const LIMIT: i64 = 524288;

fn run_encode<T>(writer: T&, input: const u8[:], out: u8[>..]&) {
    out.clear();
    var pos: i64 = 0;
    while pos < input.len {
        let end = min(input.len, pos + CHUNK);
        assert(codecs::push(writer, input[pos..end], out) == 0);
        assert(codecs::flush(writer, out) == 0);
        pos = end;
    }
    assert(codecs::finish(writer, out) == 0);
}

fn run_decode<T>(reader: T&, input: const u8[:], out: u8[:]) -> i64 {
    var pos: i64 = 0;
    var op: i64 = 0;
    while pos < input.len {
        let end = min(input.len, pos + CHUNK);
        loop {
            let avail = min(CHUNK, out.len - op);
            let used, made, rc = codecs::decode(reader, input[pos..end], out[op..op + avail]);
            assert(rc >= 0);
            pos += used;
            op += made;
            if rc != codecs::DRAIN { assert(pos == end); break; }
            assert(used > 0 || made > 0);
        }
    }
    assert(codecs::finish(reader) == 0);
    return op;
}

fn main() {
    let argv = args();
    assert(argv.len == 4 || argv.len == 5);
    let size, ok = parse_int(argv[3]);
    assert(ok && size > 0 && size <= LIMIT);
    var iters: i64 = 1;
    if argv.len == 5 {
        let n, ok2 = parse_int(argv[4]);
        assert(ok2 && n >= 1 && n <= 1000);
        iters = n;
    }
    var input: u8[>..] = [];
    assert(read_stdin(input, size) && input.len == size);
    var out: u8[>..] = [];
    // Pre-allocate and fault output buffer outside the clock, matching stock_codecs.c.
    out.resize(LIMIT + CHUNK, 0);
    var out_len: i64 = 0;
    let warmup: i64 = if iters > 1 { 3 } else { 0 };
    let total_runs = warmup + iters;
    let is_enc = argv[1] == "encode";
    let codec = argv[2];
    var total_ns: i64 = 0;

    if is_enc {
        if codec == "gzip" {
            for r in total_runs {
                let t0 = clock_ns();
                var w = codecs::encoder(codecs::GZIP, 2);
                run_encode(w, input, out);
                let dt = clock_ns() - t0;
                if r >= warmup { total_ns += dt; }
            }
            out_len = out.len;
        } else if codec == "br" {
            for r in total_runs {
                let t0 = clock_ns();
                var w = codecs::Brotli {};
                run_encode(w, input, out);
                let dt = clock_ns() - t0;
                if r >= warmup { total_ns += dt; }
            }
            out_len = out.len;
        } else {
            for r in total_runs {
                let t0 = clock_ns();
                var w = codecs::zstd(2);
                run_encode(w, input, out);
                let dt = clock_ns() - t0;
                if r >= warmup { total_ns += dt; }
            }
            out_len = out.len;
        }
    } else {
        if codec == "gzip" {
            for r in total_runs {
                let t0 = clock_ns();
                var d = codecs::decoder(codecs::GZIP, size, 262144);
                out_len = run_decode(d, input, out[..]);
                let dt = clock_ns() - t0;
                if r >= warmup { total_ns += dt; }
            }
        } else if codec == "br" {
            for r in total_runs {
                let t0 = clock_ns();
                var d = brread::Reader { wire_left: size, room: 262144, .. };
                out_len = run_decode(d, input, out[..]);
                let dt = clock_ns() - t0;
                if r >= warmup { total_ns += dt; }
            }
        } else {
            for r in total_runs {
                let t0 = clock_ns();
                var d = zsread::Reader { wire_left: size, room: 262144, .. };
                out_len = run_decode(d, input, out[..]);
                let dt = clock_ns() - t0;
                if r >= warmup { total_ns += dt; }
            }
        }
    }

    var msg: u8[>..] = [];
    binary::write_u64le(msg, (total_ns / iters) as u64);
    write_stdout(msg);
    write_stdout(out[..out_len]);
}
