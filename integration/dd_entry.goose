// Consume a raw HTTP request on stdin. The fixture driver exercises DD's
// real representation selection, encode_work and wire framing.
import std;
import os;
import codecs.stream;
import codecs.brotli;
import codecs.zstd;
import codecs.http;
import dd_http;
import http_encoding;
import dd_encoding;

fn run<T>(state: T&, req: const HttpRequest&, kind: i64, required: bool, vary: bool) {
    let buffered = req.path[..] == "/buffer" || req.path[..] == "/short";
    let header = "content-type: text/plain\netag: \"test\"\n";
    var job = EncodeJob { codec: kind, status: 200, required: required, vary: vary, .. };
    if buffered {
        job.bytes.append(header);
        job.offset = job.bytes.len;
        job.bytes.append(req.body);
        var result = Encoded { slot: job.slot, conn: -1, handle: -1, .. };
        encode_work(job, result, state, req.path[..] == "/short");
        write_stdout(result.wire);
        return;
    }
    var fields: u8[>..] = [];
    var head: u8[>..] = [];
    encoding_headers(header, kind, vary, fields);
    http_write_chunked_head(200, fields, false, head);
    write_stdout(head);
    var at: i64 = 0;
    let sizes: i64[6] = [1, 257, 32768, 3, 65537, 8191];
    var step: i64 = 0;
    loop {
        let n = min(req.body.len-at, sizes[step%sizes.len]);
        job.bytes.clear();
        job.bytes.append(req.body[at..at+n]);
        job.slot = if n == 0 { ENCODE_END } else { ENCODE_JS_PART };
        var result = Encoded { slot: job.slot, conn: -1, handle: -1, .. };
        encode_work(job, result, state, req.path[..] == "/fail" && step == 1);
        if result.failed { exit(3); }
        write_stdout(result.wire);
        if n == 0 { return; }
        at += n;
        step += 1;
    }
}

fn main() {
    var raw: u8[>..] = [];
    if !read_stdin(raw, 2097152) { exit(2); }
    var req = HttpRequest {};
    if http_parse_request(raw, 1048576, req) != 1 { exit(2); }
    let choice = encoding_request(req);
    var vary = false;
    let kind = choose_encoding(choice, 200, "content-type: text/plain\n", vary);
    if kind <= 0 {
        var wire: u8[>..] = [];
        if kind == 0 { http_write_response(200, "text/plain", "vary: Accept-Encoding\n", req.body, false, false, wire); }
        else { http_write_response(406, "", "vary: Accept-Encoding\n", "", false, false, wire); }
        write_stdout(wire);
    } else if kind == codecs::ZSTD {
        var zs = codecs::zstd();
        run(zs, req, kind, choice.required, vary);
    } else if kind == codecs::BR {
        var br = codecs::Brotli {};
        run(br, req, kind, choice.required, vary);
    } else {
        var state = codecs::encoder(kind);
        run(state, req, kind, choice.required, vary);
    }
}
