"""Assemble the opt-in worker in two temporary source trees."""
import importlib.util
import io
import runpy
import struct
import subprocess
import tarfile

from consumer import DD, ROOT, OUT, dd

LINUX = "70e3f7ca6e51b432f5c70eea2161cc67326dadae"


def module(path):
    spec = importlib.util.spec_from_file_location(path.stem, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def guest(src):
    """Generate a Scriptw fetch guest using DD's own Wasm fixture helpers."""
    dd_test = runpy.run_path(src.parent / "tests/e2e.py")
    section, vec, name, size = (dd_test[k] for k in ("wasm_section", "wasm_vec", "wasm_str", "leb_u32"))

    def field(b):
        return struct.pack("<I", len(b))+b

    header = struct.pack("<II", 200, 2)+field(b"content-type")+field(b"text/plain")+field(b"etag")+field(b'"test"')
    # Request has tag + length-prefixed method, URL and body. Advance
    # past the first two fields, copy just the body after the response
    # header, then return the packed length and pointer to DD.
    if len(header) > 63:
        raise ValueError("expected a single signed LEB byte")
    advance = bytes.fromhex("2000 2000 280200 6a 4104 6a 2100")
    fetch = (bytes.fromhex("00 2000 4101 6a 2100") + advance*2 +
             bytes.fromhex("2000 280200 2101 41") + bytes([len(header)]) +
             bytes.fromhex("2000 4104 6a 2001 fc0a0000 2001 41") + bytes([len(header)]) +
             bytes.fromhex("6a ad 4220 86 0b"))
    funcs = [bytes.fromhex("00 4100 0b"), bytes.fromhex("00 418008 0b"),
             bytes.fromhex("00 4101 0b"), fetch]
    exports = [name("memory")+b"\x02\0"]
    exports += [name(k)+bytes([0, i]) for i, k in enumerate(("dd_init", "dd_alloc", "dd_state", "dd_fetch"))]
    return (b"\0asm\1\0\0\0" + section(1, vec([bytes.fromhex(t) for t in
            ["6000017f", "60017f017f", "60027f7f017e"]])) +
            section(3, vec([bytes([i]) for i in [0, 1, 1, 2]])) + section(5, b"\1\0\1") +
            section(7, vec(exports)) + section(10, vec([size(len(f))+f for f in funcs])) +
            section(11, vec([bytes.fromhex("00 4100 0b")+size(len(header))+header])))


def archive_linux(work, checkout, revision=LINUX):
    linux = work / "linux"
    archive = subprocess.check_output(["git", "-C", checkout, "archive", revision])
    with tarfile.open(fileobj=io.BytesIO(archive)) as a:
        a.extractall(linux, filter="data")
    # Recheck every cached tool with the archived build helper.
    (linux / "build").mkdir()
    for path in OUT.glob("*.tar.gz"):
        (linux / "build" / path.name).symlink_to(path)
    return linux


def host_tree(work, checkout, src):
    linux = archive_linux(work, checkout)
    (src / "linux").symlink_to(linux / "src/linux")
    return linux


def stage(work, checkout=None):
    serial = dd(work / "dd")
    src = serial.parent
    if src.parent.name != f"dd-{DD}":
        raise ValueError("DD revision mismatch")
    worker = (src / "dd_worker.goose").read_text()
    bridge = worker[worker.index("fn scriptw_request("):worker.index("// --- Invoke a worker's fetch")]
    name = "dd_pool" if checkout else "dd_guest"
    driver = (ROOT / f"integration/{name}.goose").read_text()
    wasm = guest(src)
    driver = driver.replace("// GUEST", f"let wasm: u8[{len(wasm)}] = {list(wasm)};")
    response = (ROOT / "integration/dd_response.goose").read_text()
    entry = src / f"{name}.goose"
    if not checkout:
        entry.write_text(response + bridge + driver)
        return None, entry, serial
    linux = host_tree(work, checkout, src)
    host = module(linux / "integration/scriptw.py").interpreted(src)

    def change(old, new):
        nonlocal host
        if host.count(old) != 1:
            raise ValueError(f"Scriptw branch changed {old}")
        host = host.replace(old, new)

    # Parsed requests and contexts are lane-local. Keep all DD wire
    # conversions, input queues, guest execution and permit handling.
    change("start_turn(io,task,out);", """start_turn(io,task,out);
                var req = HttpRequest {};
                assert(http_parse_request(task.data[task.code_len..],49152,req) == 1);
                var input: u8[>..] = [];
                assert(scriptw_request(req,req.method,req.target,input));""")
    change("script_execute(eng,module,lane,task.data[task.code_len..],", "script_execute(eng,module,lane,input,")
    change("finish_turn(lane,io,out,e);", "finish_turn(lane,io,out,e,req);")
    change("out: u8[>..]&, e: wtype::Error) {", "out: u8[>..]&, e: wtype::Error, req: const HttpRequest&) {")
    change("    script_publish(lane,op,io.local_reads", """    if op != -1 {
        var status: i64 = 0;
        var fields: u8[>..] = [];
        var body: u8[>..] = [];
        assert(scriptw_response(out,status,fields,body,false));
        represent(lane,req,status,fields,body);
        return;
    }
    script_publish(lane,op,io.local_reads""")
    # The host and response driver both import std/os.
    response = response.replace("import std;\nimport os;\n", "")
    entry.write_text(host + "\n" + response + bridge + driver)
    return module(linux / "tests/audit.py"), entry, serial
