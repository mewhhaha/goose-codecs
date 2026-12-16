// Raw HTTP in and out, with one encoder per response.
fn emit(lane: i64, data: const u8[:], last: bool) -> bool {
    write_stdout(data);
    return true;
}
fn failed_write(lane: i64) { exit(3); }

fn main() {
    var raw: u8[>..] = [];
    if !read_stdin(raw, 2097152) { exit(2); }
    var req = HttpRequest {};
    if http_parse_request(raw, 1048576, req) != 1 { exit(2); }
    represent(0,req,200,"content-type: text/plain\netag: \"test\"\n",req.body);
}
