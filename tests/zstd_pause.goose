// Read a skippable frame followed by a stock frame. Exercise empty sink
// calls in the middle of the skipped payload and at a frame boundary.
import std;
import os;
import codecs.stream;
import codecs.decode;
import codecs.zs_read;
import codecs.zr.blocks;

fn main() {
    var input: u8[>..] = [];
    read_stdin(input);
    var d = zsread::Reader { wire_left: input.len, room: 5, max_frames: 2, .. };
    var out: u8[5] = [0;5];
    let used, made, state = codecs::decode(d,input[..8],out[..]);
    assert(used == 8 && made == 0 && state == codecs::NEED_INPUT);
    let u, m, paused = codecs::decode(d,input[8..],out[..0]);
    assert(u == 0 && m == 0 && paused == codecs::DRAIN);
    let a, b, boundary = codecs::decode(d,input[8..12],out[..]);
    assert(a == 4 && b == 0 && boundary == codecs::NEED_INPUT);
    let x, y, stopped = codecs::decode(d,input[12..],out[..0]);
    assert(x == 0 && y == 0 && stopped == codecs::DRAIN);
    assert(d.wire_left == input.len-12 && d.frames == 1 && d.phase == codecs::ZS_DONE);
    let n, count, rc = codecs::decode(d,input[12..],out[..]);
    assert(n == input.len-12 && count == 5 && rc == codecs::END);
    assert(codecs::finish(d) == 0);
    write_stdout(out);
}
