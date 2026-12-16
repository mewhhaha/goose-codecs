import std;
import os;
import codecs.stream;
import codecs.decode;
import codecs.br.reader;
import codecs.br_decode;
import codecs.zs_read;
import codecs.zr.blocks;

// Exit codes are positive magnitudes of decoder errors. Command-line
// parameters allow callers to bound wire bytes and plaintext independently.
fn main() {
    let argv = args();
    let sequence = argv.len > 1 && argv[1] == "zstd-sequence";
    let extra = if sequence { 2 } else { 0 };
    if argv.len < 4+extra || argv.len > 7+extra {
        write_stderr("decode.elf gzip|raw|zlib|br|zstd max_input max_output [read_size [write_size [cancel_after]]]\n");
        write_stderr("decode.elf zstd-sequence max_input max_output max_frames max_window [read_size [write_size [cancel_after]]]\n");
        exit(9);
    }
    let kind = if argv[1] == "gzip" { codecs::GZIP } else if argv[1] == "raw" { codecs::RAW }
        else if argv[1] == "zlib" { codecs::ZLIB } else { -1 };
    var options: i64[7] = [0, 0, 1, 8388608, 32768, 32768, -1];
    for i in 2..argv.len {
        let n, ok = parse_int(argv[i]);
        if !ok || n < 0 { exit(9); }
        let slot = if i < 4 || sequence { i-2 } else { i };
        options[slot] = n;
    }
    let chunk = options[4];
    let room = options[5];
    if chunk < 1 || chunk > 32768 || room < 1 || room > 32768 { exit(9); }
    if argv[1] == "zstd" || sequence {
        if options[2] < 1 || options[2] > codecs::ZS_MAX_FRAMES || options[3] < 1 || options[3] > codecs::ZS_MAX_WINDOW { exit(9); }
        var zs = zsread::Reader { wire_left: options[0], room: options[1], max_window: options[3], max_frames: options[2], .. };
        run(zs,chunk,room,options[6]);
        return;
    }
    if argv[1] == "br" {
        var br = brread::Reader { wire_left: options[0], room: options[1], .. };
        run(br,chunk,room,options[6]);
        return;
    }
    var d = codecs::decoder(kind, options[0], options[1]);
    run(d,chunk,room,options[6]);
}

fn run<T>(d: T&, chunk: i64, room: i64, stop: i64) {
    var data: u8[>..] = [];
    var buf: u8[32768] = [0; 32768];
    var calls: i64 = 0;
    while read_stdin(data, chunk) {
        var pos: i64 = 0;
        loop {
            if calls == stop { codecs::cancel(d); }
            let used, made, rc = codecs::decode(d, data[pos..], buf[..room]);
            calls += 1;
            if rc < 0 { exit(-rc); }
            write_stdout(buf[..made]);
            pos += used;
            if rc != codecs::DRAIN { assert(pos == data.len); break; }
            assert(used > 0 || made > 0);
        }
        data.clear();
    }
    let rc = codecs::finish(d);
    if rc < 0 { exit(-rc); }
}
