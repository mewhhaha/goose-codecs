// Feed Pen's launcher-sized sequential blocks through stdin. The original
// launcher protocol, site destination selection and publishing are excluded.
import std;
import os;
import binary;
import sha256;

fn staging_error(message: const u8[:]) -> bool {
    write_stderr(message);
    return false;
}

const PUSH_BLOCK: i64 = 1048576;
var next_block: i64 = 0;
fn package_block(path: const u8[:], index: i64, data: u8[>..]&) -> bool {
    if path != "site/game.tar" || index != next_block { return false; }
    next_block += 1;
    data.clear();
    return read_stdin(data, PUSH_BLOCK);
}

fn main() {
    var hash = SiteHash { state: Sha256State {} };
    var zip = WebZip {};
    zip.partial.append("export.zip");
    if !write_file(zip.partial, "") { exit(2); }
    var worker: u8[>..] = [];
    // The test passes a little-endian fixture length followed by the
    // package bytes only for the streamed (>8 MiB) path.
    var size: u8[>..] = [];
    if !read_stdin(size, 4) || size.len != 4 { exit(2); }
    let n, _ = binary::read_u32le(size, 0);
    if !site_file(hash, zip, "site", "game.tar", n as i64, worker) || !zip_close(zip) { exit(1); }
    write_stdout(worker);
}
