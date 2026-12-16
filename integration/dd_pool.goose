import json;
import dd_common;
import platform.http;
import linux.fd;
import linux.wakeup;

var wake: i64 = -1;
fn dd_notify() { assert(linux::notify(wake) == 0); }

fn failed_write(lane: i64) {
    script_publish(lane,-1,0,0,StorageToken {},"","","");
}

// Emit one owned packet and wait for the receiving lane's credit. DD
// releases the guest permit before this function can park. Each worker
// accepts only one active request, so a credit cannot overtake a request.
fn emit(lane: i64, data: const u8[:], last: bool) -> bool {
    assert(data.len <= 61440);
    script_publish(lane,if last { -2 } else { SCRIPTW_STREAM_CHUNK },0,0,StorageToken {},data,"","");
    if last { return true; }
    let ack = script_receive(lane);
    assert(ack.lane == lane && ack.key == 0);
    if ack.status < 0 { failed_write(lane); return false; }
    return true;
}

fn main() {
    // GUEST
    wake = linux::wakeup();
    assert(wake >= 0);
    executor::init(2);
    qlimit<ScriptResult>(2);
    var err: u8[>..] = [];
    assert(script_prepare(1,wasm,err));
    var raw: u8[>..] = [];
    assert(read_stdin(raw,106511));
    let lanes = raw[0] as i64;
    let rounds = binary::u32le(raw,1) as i64;
    let flow = raw[5] as i64;
    assert(flow <= 2 && (flow == 0 || lanes == 2));
    assert(lanes >= 1 && lanes <= 2 && rounds > 0 && rounds <= 1024);
    var pos: i64 = 6;
    var starts: i64[2] = [0;2];
    var ends: i64[2] = [0;2];
    for lane in lanes {
        let n = binary::u32le(raw,pos) as i64;
        pos += 4;
        assert(n <= 53248);
        starts[lane] = pos;
        ends[lane] = pos+n;
        pos += n;
    }
    assert(pos == raw.len);
    for turn in rounds {
        var done: i64 = 0;
        let hold = turn == 0 && flow > 0;
        var parked = false;
        var parts: i64[2] = [0;2];
        for lane in lanes {
            if hold && lane == 1 { continue; }
            assert(dd_scriptw_submit(lane,1,raw[starts[lane]..ends[lane]],0,0,false,StorageToken {}) == 0);
        }
        while done != (1<<lanes)-1 {
            let item, ready = qget<ScriptResult>(5000);
            assert(ready && item.lane >= 0 && item.lane < lanes);
            let lane = item.lane;
            assert(!parked || lane == 1);
            assert((done&(1<<lane)) == 0 && item.data.len == item.first);
            var head: u8[>..] = [lane as u8, item.op as! u8];
            binary::write_u32le(head,item.data.len as u32);
            write_stdout(head);
            write_stdout(item.data);
            if item.op == SCRIPTW_STREAM_CHUNK {
                parts[lane] += 1;
                if hold && lane == 0 && parts[lane] == 2 {
                    // Leave lane 0 blocked after its first flush. A second
                    // complete request must progress before we return credit.
                    parked = true;
                    assert(dd_scriptw_submit(1,1,raw[starts[1]..ends[1]],0,0,false,StorageToken {}) == 0);
                } else {
                    let ack = ScriptTask { lane: lane, .. };
                    script_send(lane,ack);
                }
            } else {
                assert(item.op == -1 || item.op == -2);
                done |= 1<<lane;
                if parked {
                    assert(lane == 1 && item.op == -2);
                    let ack = ScriptTask { lane: 0, status: if flow == 2 { -1 } else { 0 }, .. };
                    script_send(0,ack);
                    parked = false;
                }
            }
        }
    }
    script_shutdown();
    assert(linux::close(wake) == 0);
}
