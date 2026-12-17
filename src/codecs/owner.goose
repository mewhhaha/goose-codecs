// Each serial executor owns an independent table. The transport separately
// validates connection, stream and operation identities before dispatch.
namespace codecs;

import codecs.http;
import codecs.stream;
import codecs.brotli;
import codecs.zstd;

root struct Owner {
    kind: i64[8] = [0;8],
    def: Encoder[>..] = [],
    br: Brotli[>..] = [],
    zs: Zstd[>..] = [],
}

// Allocate typed storage on first use. Reinitialization overwrites the
// whole stream. No state is allocated or copied by the event loop.
fn encoder_new(s: Owner&, i: i64, kind: i64) -> bool {
    if i < 0 || i >= s.kind.len || s.kind[i] != 0 || !http_available(kind) { return false; }
    if kind == BR {
        if i >= s.br.len { s.br.resize(i+1,Brotli {}); }
        else { s.br[i] = Brotli {}; }
    } else if kind == ZSTD {
        if i >= s.zs.len { s.zs.resize(i+1,zstd()); }
        else { s.zs[i] = zstd(); }
    } else {
        if i >= s.def.len { s.def.resize(i+1,encoder(kind)); }
        else { restart_http(s.def[i],kind); }
    }
    s.kind[i] = kind;
    return true;
}

fn encoder_drop(s: Owner&, i: i64) {
    if i >= 0 && i < s.kind.len { s.kind[i] = 0; }
}

// As in DD, a short output or other failure terminates the stream.
// The caller must discard any partial output in that case.
fn encoder_write(s: Owner&, i: i64, input: const u8[:], output: u8[:], final: bool) -> i64 {
    if i < 0 || i >= s.kind.len || s.kind[i] == 0 { return -1; }
    var n: i64 = -1;
    if s.kind[i] == BR { n = write_chunk(s.br[i],input,output,final); }
    else if s.kind[i] == ZSTD { n = write_chunk(s.zs[i],input,output,final); }
    else { n = write_chunk(s.def[i],input,output,final); }
    if final || n < 0 { encoder_drop(s,i); }
    return n;
}
