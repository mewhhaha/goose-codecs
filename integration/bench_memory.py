"""C65. Measure process trees at matching DD request boundaries, outside latency trials."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from hashlib import sha256
import os
from pathlib import Path
import re
import shutil
import sys
import tempfile
from threading import Barrier
import time
import zlib

import bench_gzip as bench

# KiB from smaps_rollup. No per-VMA rounding on totals. Executable
# subdivisions come separately from smaps at drained boundaries.
KEYS = "Rss Pss Private_Clean Private_Dirty Pss_Anon Pss_File Pss_Shmem".split()
BLOCK = bench.profile_gzip.BLOCK
ROUNDS = 5
BATCHES = 26


def pages(pid, detail):
    base = Path("/proc",str(pid))
    counts = {k:int(v) for k,v in re.findall(r"^(\w+):\s*(\d+) kB",
        (base/"smaps_rollup").read_text(),flags=re.M)}
    assert counts["Private_Hugetlb"]==counts["Shared_Hugetlb"]==counts["Swap"]==0
    assert 0<=counts["Pss"]-sum(counts[k] for k in KEYS[4:])<=2
    threads = len(list((base/"task").iterdir()))
    by_type = [-1,-1]
    if detail:
        by_type = [0,0]
        for line in (base/"smaps").read_text().splitlines():
            if line[0].isdigit() or re.match("[a-f][0-9a-f]*-",line):
                parts = line.split()
                executable = "x" in parts[1]
                file_backed = int(parts[4]) != 0
            elif line.startswith("Pss:") and executable:
                by_type[0 if file_backed else 1] += int(line.split()[1])
    return [threads,*(counts[k] for k in KEYS),*by_type]


def exercise(ev,servers):
    roles = {}
    groups = {}
    for name,_,pid in servers:
        children = bench.workers(pid)
        assert len(children)==(0 if name=="stock" else 4)
        roles[name] = ["server"] if not children else ["loop","owner0","owner1","guest0","guest1"]
        groups[name] = [pid,*children]

    def snapshot(mode,step,detail=False):
        for name,_,_ in servers:
            start = time.monotonic_ns()
            values = [pages(p,detail) for p in groups[name]]
            span = time.monotonic_ns()-start
            for role,value in zip(roles[name],values,strict=True):
                print("sample",mode,step,name,role,span,*value)

    # Validate role attribution independently of process number. The pinned
    # fixture forks owners first. Only the two guests do work on identity.
    def clocks():
        return {p:time.clock_gettime_ns((~p<<3)|2) for p in groups["C64"]}

    def client(port,mode,wire,barrier):
        with ev.request(port,"bulk",mode,BLOCK) as sock, ev.response(sock) as r:
            assert r.chunked and r.getheader("Content-Encoding","identity")==mode
            first = r.read(1)
            assert first==wire[:1]
            if barrier:
                barrier.wait()
                barrier.wait()
            body = first+r.read()
            assert body==wire and (zlib.decompress(body,31) if mode=="gzip" else body)==BLOCK*8

    snapshot("ready",0,True)
    for _,port,_ in servers:
        assert ev.read(port,"ok")==b"first-version"
    snapshot("sentinel",0,True)
    gzip = bench.profile_gzip.expected()
    stock = gzip[:9]+bytes([3])+gzip[10:]
    assert sha256(stock).hexdigest()==bench.profile_gzip.STOCK
    with ThreadPoolExecutor(2) as pool:
        for mode in ("identity","gzip"):
            before = clocks()
            for batch in range(ROUNDS*BATCHES):
                order = servers[::-1] if batch%2 else servers
                for name,port,pid in order:
                    wire = (stock if name=="stock" else gzip) if mode=="gzip" else BLOCK*8
                    # Both responses have begun. Hold the readers, never
                    # the servers. The kernel may already buffer the tail.
                    gate = Barrier(3,timeout=10) if batch%BATCHES in (0,1,7,13,19,25) else None
                    futures = [pool.submit(client,port,mode,wire,gate) for _ in range(2)]
                    if gate:
                        gate.wait()
                        try:
                            start = time.monotonic_ns()
                            values = [pages(p,False) for p in groups[name]]
                            span = time.monotonic_ns()-start
                        finally:
                            gate.wait()
                        for role,value in zip(roles[name],values,strict=True):
                            print("sample",mode,batch+1,name,role,span,*value)
                    for future in futures:
                        future.result()
                if batch==0:
                    snapshot(mode+"-first",0,True)
            snapshot(mode+"-drained",0,True)
            for name,_,pid in servers:
                assert groups[name]==[pid,*bench.workers(pid)]
            cpu = [ns-before[p] for p,ns in clocks().items()]
            print("role_cpu_ns",mode,*cpu)
            if mode=="identity":
                assert max(cpu[1:3]) < min(cpu[3:])/10
            else:
                assert min(cpu[1:3])>1_000_000
    for _,port,_ in servers:
        assert ev.read(port,"ok")==b"first-version"


def run(work,ev,elf,native):
    main = (work/"native/fixture/server/event_server.goose").read_text().split("fn main() {")[-1]
    assert main.index("start_pool();") < main.index("thread_spawn(script_thread")
    assert sha256(native.read_bytes()).hexdigest()==bench.NATIVE
    print("C64",os.environ["GOOSE_OPT"],sha256(elf.read_bytes()).hexdigest(),elf.stat().st_size,
          "CPUs",sorted(os.sched_getaffinity(0)))
    print("columns mode batch arm role scan_ns threads",*KEYS,"exec_file exec_other")
    count = 2+4*ROUNDS*BATCHES
    path = work/"first-version"
    with ExitStack() as stack:
        other = stack.enter_context(bench.reference(work,native,path/"control.db"))
        directory = work/"candidate"
        shutil.copytree(path,directory)
        leaders = []
        port,stats = stack.enter_context(ev.server(elf,b"",count,bench.DEADLINE,cwd=directory,leaders=leaders))
        exercise(ev,[("C64",port,leaders[0]),*other])
    record, = stats
    assert record.parallel>=2 and record.cancelled==0 and record.served==count
    assert record.started==count-2 and record.emitted==8*record.started
    print("PASS",count)


if __name__=="__main__":
    if not __debug__ or len(sys.argv)!=5 or len(os.sched_getaffinity(0))!=2:
        raise SystemExit("use two CPUs, bench_memory.py LINUX SQLITE STOCK_DD NATIVE_STOCK")
    linux,sqlite,stock,native = (Path(p).resolve() for p in sys.argv[1:])
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        ev,elf,_ = bench.build_native(work,linux,instrument=lambda _:None,sqlite=sqlite,
                                     revision=bench.LINUX,routed=True)
        bench.snapshots(ev,work/"native/fixture/server",stock,work)
        run(work,ev,elf,native)
