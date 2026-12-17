// Standalone probe of the same DD writer state. Wait for acknowledgment
// between admission and active use, then just after the final trailer.
import std;
import os;
import binary;
import codecs.owner;
fn mark(writers: i64, data: const u8[:]) {
    var header: u8[>..] = [];
    binary::write_u32le(header,writers as u32);
    binary::write_u32le(header,data.len as u32);
    write_stdout(header);
    write_stdout(data);
    flush_stdout();
    header.clear();
    assert(read_stdin(header,1) && header.len == 1 && header[0] == 1);
}
fn main() {
    var s = codecs::Owner {};
    var input: u8[>..] = [];
    var wire: u8[>..] = [];
    assert(read_stdin(input,32768) && input.len == 32768);
    mark(s.def.len,"");
    for i in 8 {
        assert(codecs::encoder_new(s,i,3));
        mark(s.def.len,"");
        for _ in 8 {
            assert(codecs::encoder_write_owned(s,i,input,wire,37888,false) == wire.len);
            mark(s.def.len,wire);
        }
    }
    for i in 8 {
        assert(codecs::encoder_write_owned(s,i,"",wire,1024,true) == wire.len);
        mark(s.def.len,wire);
    }
}
