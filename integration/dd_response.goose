// One caller owns every encoder from selection through the last accepted
// write. The sink returns false on cancellation and may park for credit.
import std;
import os;
import codecs.stream;
import codecs.brotli;
import codecs.zstd;
import codecs.http;
import dd_http;
import http_encoding;
import dd_encoding;

fn run<T>(state: T&, lane: i64, req: const HttpRequest&, status: i64, header: const u8[:],
          body: const u8[:], kind: i64, required: bool, vary: bool) {
    var job = EncodeJob { codec: kind, status: status, required: required, vary: vary, .. };
    if req.path[..] == "/buffer" || req.path[..] == "/short" {
        job.bytes.append(header);
        job.offset = job.bytes.len;
        job.bytes.append(body);
        var result = Encoded { slot: job.slot, conn: -1, handle: -1, .. };
        encode_work(job, result, state, req.path[..] == "/short");
        let _ = emit(lane,result.wire,true);
        return;
    }
    var fields: u8[>..] = [];
    var head: u8[>..] = [];
    encoding_headers(header, kind, vary, fields);
    http_write_chunked_head(status, fields, false, head);
    if !emit(lane,head,false) { return; }
    var at: i64 = 0;
    let sizes: i64[6] = [1, 257, 32768, 3, 65537, 8191];
    var step: i64 = 0;
    loop {
        let n = min(body.len-at, sizes[step%sizes.len]);
        job.bytes.clear();
        job.bytes.append(body[at..at+n]);
        job.slot = if n == 0 { ENCODE_END } else { ENCODE_JS_PART };
        var result = Encoded { slot: job.slot, conn: -1, handle: -1, .. };
        encode_work(job, result, state, req.path[..] == "/fail" && step == 1);
        if result.failed { failed_write(lane); return; }
        if !emit(lane,result.wire,n == 0) || n == 0 { return; }
        at += n;
        step += 1;
    }
}

fn represent(lane: i64, req: const HttpRequest&, status: i64, header: const u8[:], body: const u8[:]) {
    let choice = encoding_request(req);
    var vary = false;
    let kind = choose_encoding(choice, status, header, vary);
    if kind <= 0 {
        var wire: u8[>..] = [];
        if kind == 0 {
            var fields: u8[>..] = [];
            encoding_headers(header,0,vary,fields);
            http_write_response(status,"",fields,body,false,false,wire);
        } else { http_write_response(406,"","vary: accept-encoding\n","",false,false,wire); }
        let _ = emit(lane,wire,true);
    } else if kind == codecs::ZSTD {
        var zs = codecs::zstd();
        run(zs,lane,req,status,header,body,kind,choice.required,vary);
    } else if kind == codecs::BR {
        var br = codecs::Brotli {};
        run(br,lane,req,status,header,body,kind,choice.required,vary);
    } else {
        var state = codecs::encoder(kind);
        run(state,lane,req,status,header,body,kind,choice.required,vary);
    }
}
