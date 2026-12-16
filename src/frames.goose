// Test transport. The first two bytes select format and level+2. Each request
// is an op and u32le size followed by bytes. Reply with i32le result and
// u32le output size, then only the bytes produced by this one call.
import std;
import os;
import binary;
import codecs.stream;
import codecs.brotli;
import codecs.zstd;

fn drive<T>(state: T&) {
    var header: u8[>..] = [];
    var input: u8[>..] = [];
    var out: u8[>..] = [];
    loop {
        header.clear();
        if !read_stdin(header, 5) { return; }
        if header.len != 5 { exit(2); }
        let size, _ = binary::read_u32le(header, 1);
        input.clear();
        if size > 1048576 { exit(2); }
        if size > 0 && (!read_stdin(input, size as i64) || input.len != size) { exit(2); }
        out.clear();
        // Catch overwriting or clearing a caller's existing output.
        out.push(42);
        let rc = match header[0] {
            'P' => codecs::push(state, input, out),
            'F' => codecs::flush(state, out),
            'E' => codecs::finish(state, out),
            _ => -1,
        };
        if out.len < 1 || out[0] != 42 { exit(3); }
        header.clear();
        binary::write_u32le(header, rc as! u32);
        binary::write_u32le(header, (out.len-1) as u32);
        write_stdout(header);
        write_stdout(out[1..]);
    }
}

fn main() {
    var start: u8[>..] = [];
    if !read_stdin(start, 2) || start.len != 2 { exit(2); }
    if start[0] == codecs::ZSTD {
        var z = codecs::zstd((start[1] as i64)-2);
        drive(z);
        return;
    }
    if start[0] == codecs::BR {
        var br = codecs::Brotli {};
        drive(br);
        return;
    }
    var state = codecs::encoder(start[0] as i64, (start[1] as i64)-2);
    drive(state);
}
