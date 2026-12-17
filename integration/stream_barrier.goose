// The client can request release before the next timer message reaches
// the scheduler. Wait until BOTH real jobs have parked. Do not create a
// reply, pump a writer, release an executor or change either deadline.
var held = false;
var requested = false;
var released = false;

fn release_pair() {
    if !requested { return; }
    var timer: i64 = -1;
    var writer: i64 = -1;
    for slot in SCRIPTW_SLOTS {
        let job = g_fetch.jobs[slot];
        if job.state == FETCH_TIMER { timer = slot; }
        if job.state == FETCH_WRITE { writer = slot; }
    }
    if timer < 0 || writer < 0 { return; }
    let blocked = g_fetch.jobs[writer];
    let conn = g_pool.conns[blocked.conn];
    assert(conn.active && conn.handle == blocked.stream_handle && g_pool.slots[conn.out_slot].len > 0);
    assert(!executor::expired(blocked.deadline) && !executor::expired(g_fetch.jobs[timer].deadline));
    g_fetch.jobs[timer].wake = 1;
    requested = false;
    held = false;
    released = true;
}
