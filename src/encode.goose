import std;
import os;
import codecs.stream;
import codecs.brotli;
import codecs.zstd;

fn encode<T>(state: T&) {
    var data: u8[>..] = [];
    var out: u8[>..] = [];
    while read_stdin(data, 32768) {
        if codecs::push(state, data, out) != 0 { exit(1); }
        write_stdout(out);
        out.clear();
        data.clear();
    }
    if codecs::finish(state, out) != 0 { exit(1); }
    write_stdout(out);
}

fn main() {
    let argv = args();
    if argv.len == 2 {
        if argv[1] == "zstd" {
            var z = codecs::zstd();
            encode(z);
            return;
        }
        if argv[1] == "br" {
            var br = codecs::Brotli {};
            encode(br);
            return;
        }
        let kind = if argv[1] == "gzip" { codecs::GZIP } else if argv[1] == "raw" { codecs::RAW }
            else if argv[1] == "zlib" { codecs::ZLIB } else { -1 };
        if kind >= 0 {
            var state = codecs::encoder(kind);
            encode(state);
            return;
        }
    }
    write_stderr("usage: encode.elf gzip|raw|zlib|br|zstd\n");
    exit(2);
}
