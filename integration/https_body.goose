// Included in the staged DD client module. DD publishes a complete JSON
// response, so keep provisional plaintext private until checksum and EOF.
struct Content {
    selected: bool = false,
    encoded: bool = false,
    decoder: codecs::Decoder,
    plain: u8[>..] = [],
}

fn drain_content(state: Content&, c: https::Client&, deadline: i64) -> bool {
    if c.response.phase < http1::FIXED || c.response.head ||
       c.response.status == 204 || c.response.status == 304 { return true; }
    if !state.selected {
        var pos: i64 = 0;
        var seen = false;
        loop {
            let k, v = next_header(c.response.headers[..], pos, false);
            if k.len == 0 { break; }
            if !ascii_eq_ignore_case(k, "content-encoding") { continue; }
            if seen { return false; }
            seen = true;
            if ascii_eq_ignore_case(v, "identity") { continue; }
            if !ascii_eq_ignore_case(v, "gzip") { return false; }
            state.encoded = true;
        }
        state.selected = true;
    }
    if !state.encoded { return true; }
    var scratch: u8[4096] = [0; 4096];
    var at: i64 = 0;
    loop {
        if clock_ns() >= deadline {
            codecs::cancel(state.decoder);
            return false;
        }
        let used, made, rc = codecs::decode(state.decoder, c.response.body[at..], scratch);
        if rc < 0 { return false; }
        state.plain.append(scratch[..made]);
        at += used;
        if rc != codecs::DRAIN { break; }
    }
    if at != c.response.body.len { return false; }
    c.response.body.clear();
    return c.state != https::COMPLETE || codecs::finish(state.decoder) == 0;
}
