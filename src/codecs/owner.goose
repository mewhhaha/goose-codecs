// Each serial executor owns an independent table. The transport separately
// validates connection, stream and operation identities before dispatch.
namespace codecs;

import codecs.http;
import codecs.stream;
import codecs.brotli;
import codecs.zstd;

root struct Owner {
    kind: i64[8] = [0;8],
    // Route IDs rotate even at concurrency one. Map live DEFLATE routes
    // onto dense writers, so retained storage follows peak concurrency.
    writer: i64[8] = [-1;8],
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
        var busy: bool[8] = [false;8];
        for index in s.writer {
            if index >= 0 { busy[index] = true; }
        }
        var index = 0;
        while busy[index] { index++; }
        // One of the eight routes is free, so a writer always exists
        // or can be appended. No live stream ever changes its index.
        if index == s.def.len { s.def.push(encoder(kind)); }
        else { restart_http(s.def[index],kind); }
        s.writer[i] = index;
    }
    s.kind[i] = kind;
    return true;
}

fn encoder_drop(s: Owner&, i: i64) {
    if i >= 0 && i < s.kind.len { s.kind[i] = 0; s.writer[i] = -1; }
}

// As in DD, a short output or other failure terminates the stream.
// The caller must discard any partial output in that case.
fn encoder_write(s: Owner&, i: i64, input: const u8[:], output: u8[:], final: bool) -> i64 {
    if i < 0 || i >= s.kind.len || s.kind[i] == 0 { return -1; }
    var n: i64 = -1;
    if s.kind[i] == BR { n = write_chunk(s.br[i],input,output,final); }
    else if s.kind[i] == ZSTD { n = write_chunk(s.zs[i],input,output,final); }
    else { n = write_chunk(s.def[s.writer[i]],input,output,final); }
    if final || n < 0 { encoder_drop(s,i); }
    return n;
}

// The DD worker owns the result and can discard it on failure. For one
// bounded piece, use the result as scratch. Preserve the same output
// budget and terminal state as the fixed-slice interface.
fn encoder_write_owned(s: Owner&, i: i64, input: const u8[:], out: u8[>..]&, limit: i64, final: bool) -> i64 {
    if i < 0 || i >= s.kind.len || s.kind[i] == 0 { return -1; }
    out.clear();
    if limit < 0 { encoder_drop(s,i); return -1; }
    if input.len > 32768 {
        out.resize(limit,0);
        let n = encoder_write(s,i,input,out[..],final);
        if n < 0 { out.clear(); } else { out.resize(n); }
        return n;
    }
    var rc: i64 = -1;
    if s.kind[i] == BR { rc = emit_piece(s.br[i],input,out,true,final); }
    else if s.kind[i] == ZSTD { rc = emit_piece(s.zs[i],input,out,true,final); }
    else { rc = emit_piece(s.def[s.writer[i]],input,out,true,final); }
    if final || rc != 0 || out.len > limit { encoder_drop(s,i); }
    if rc != 0 || out.len > limit { out.clear(); return if rc != 0 { rc } else { -1 }; }
    return out.len;
}
