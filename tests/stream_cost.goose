// Isolated one-stream timing. Input and output transport are outside the clock.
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

fn encode<T>(writer: T&, input: const u8[:], out: u8[>..]&) {
    for i in 8 {
        assert(codecs::push(writer,input[i*32768..(i+1)*32768],out) == 0);
        assert(codecs::flush(writer,out) == 0);
    }
    assert(codecs::finish(writer,out) == 0);
}

fn expand<T>(reader: T&, input: const u8[:], out: u8[>..]&) {
    var buf: u8[32768] = [0; 32768];
    var pos: i64 = 0;
    while pos < input.len {
        let end = min(input.len,pos+32768);
        loop {
            let used, made, rc = codecs::decode(reader,input[pos..end],buf[..]);
            assert(rc >= 0);
            out.append(buf[..made]);
            pos += used;
            if rc != codecs::DRAIN { assert(pos == end); break; }
            assert(used > 0 || made > 0);
        }
    }
    assert(codecs::finish(reader) == 0);
}

fn main() {
    let argv = args();
    let size, ok = parse_int(argv[3]);
    assert(ok && size > 0 && size <= 524288);
    var input: u8[>..] = [];
    assert(read_stdin(input,size) && input.len == size);
    var out: u8[>..] = [];
    var msg: u8[>..] = [];
    let start = clock_ns();
    if argv[1] == "encode" {
        if argv[2] == "gzip" {
            var w = codecs::encoder(codecs::GZIP,2);
            encode(w,input,out);
        } else if argv[2] == "br" {
            var w = codecs::Brotli {};
            encode(w,input,out);
        } else {
            var w = codecs::zstd(2);
            encode(w,input,out);
        }
    } else {
        if argv[2] == "gzip" {
            var r = codecs::decoder(codecs::GZIP,size,262144);
            expand(r,input,out);
        } else if argv[2] == "br" {
            var r = brread::Reader { wire_left: size, room: 262144, .. };
            expand(r,input,out);
        } else {
            var r = zsread::Reader { wire_left: size, room: 262144, .. };
            expand(r,input,out);
        }
    }
    let elapsed = clock_ns()-start;
    binary::write_u64le(msg,elapsed as u64);
    write_stdout(msg);
    write_stdout(out);
}
