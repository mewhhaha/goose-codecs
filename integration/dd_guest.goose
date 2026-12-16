// Independent single-request gate for the same generated guest and DD frames.
// No queue or Linux scheduler is linked into this control.
import json;
import dd_common;
import platform.http;
import wtime.types.error;
import wtime.types.features;
import wtime.types.types;
import wtime.decode.module;
import wtime.runtime.engine;
import wtime.runtime.store;
import wtime.runtime.exec;

fn invoke(eng: wrt::Engine&, s: wrt::Store&, name: const u8[:], args: const wtype::Value[:]) -> u64 {
    let ex, found = wrt::store_instance_export(s,0,name);
    assert(found);
    let result = wrt::invoke_func(eng,s,ex.addr,args);
    assert(result.kind == wrt::OutcomeKind.Returned);
    return s.last_results[result.results_start].lo;
}

fn emit(lane: i64, data: const u8[:], last: bool) -> bool {
    write_stdout(data);
    return true;
}

fn failed_write(lane: i64) { exit(3); }

fn main() {
    // GUEST
    var raw: u8[>..] = [];
    assert(read_stdin(raw,53249) && raw.len <= 53248);
    var req = HttpRequest {};
    assert(http_parse_request(raw,49152,req) == 1);
    var input: u8[>..] = [];
    assert(scriptw_request(req,req.method,req.target,input));
    var pool = wdec::Module {};
    var eng = wrt::Engine { pool: pool, .. };
    var cfg = wtype::config_untrusted_worker();
    let engine_init_error = wrt::engine_init(eng,cfg);
    assert(wtype::err_is_ok(engine_init_error));
    let module, e = wrt::engine_compile_module(eng,wasm);
    assert(wtype::err_is_ok(e));
    var s = wrt::Store {};
    wrt::store_init(s,eng);
    let inst, err = wrt::instantiate_module(eng,s,module);
    assert(wtype::err_is_ok(err) && inst == 0);
    assert(invoke(eng,s,"dd_init",[]) == 0);
    let n = wtype::val_u32(input.len as u32);
    let ptr = invoke(eng,s,"dd_alloc",[n]);
    let mem_write_slice_error = wrt::mem_write_slice(s,0,ptr,input);
    assert(wtype::err_is_ok(mem_write_slice_error));
    let packed = invoke(eng,s,"dd_fetch",[wtype::val_u32(ptr as u32),n]);
    var out: u8[>..] = [];
    let mem_read_slice_error = wrt::mem_read_slice(s,0,packed as! u32,packed>>32,out);
    assert(wtype::err_is_ok(mem_read_slice_error));
    var status: i64 = 0;
    var fields: u8[>..] = [];
    var body: u8[>..] = [];
    assert(scriptw_response(out,status,fields,body,false));
    represent(0,req,status,fields,body);
}
