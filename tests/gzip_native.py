"""Rotate native stock zlib, pinned prior and current direct AOT programs."""
import os
import resource
import time
from hashlib import sha256
from pathlib import Path
import statistics
import struct
import subprocess
import tempfile

import stream_cost as cost
from profile_gzip import BLOCK

BASE = "30e0d32152cc54f164e141736191dd3e9f578312"


def stock(folder):
    exe = folder/"stock-zlib"
    subprocess.run(["cc","-std=c11","-Wall","-Wextra","-Werror","-O2",
                    Path(__file__).with_name("zlib_cost.c"),"-lz","-o",exe], check=True)
    return exe


def measure(profile, exes, name, data, op):
    wire = cost.reference("encode","gzip",data)[1]
    src = data if op=="encode" else wire
    results = {}
    times = {arm:[] for arm in cost.ARMS}
    outer = {arm:[] for arm in cost.ARMS}
    cpu = {arm:0 for arm in cost.ARMS}

    def process_us():
        r = resource.getrusage(resource.RUSAGE_CHILDREN)
        return round(1e6*(r.ru_utime+r.ru_stime))
    for turn in range(-3,45):
        index = turn%3
        for arm in cost.ARMS[index:]+cost.ARMS[:index]:
            before = process_us()
            start = time.monotonic_ns()
            reply = subprocess.check_output([exes[arm],op,"gzip",str(len(src))],input=src,timeout=15)
            elapsed = time.monotonic_ns()-start
            cpu_us = process_us()-before
            ns, = struct.unpack_from("<Q",reply)
            result = reply[8:]
            assert 0 < ns <= elapsed and result == results.setdefault(arm,result)
            if turn >= 0:
                times[arm].append(ns)
                outer[arm].append(elapsed)
                cpu[arm] += cpu_us
    assert results["before"] == results["candidate"]
    assert results["stock"] == (wire if op=="encode" else data)
    if op=="encode":
        assert cost.reference("decode","gzip",results["candidate"])[1]==data
        if name=="B12":
            assert results["candidate"]==wire[:9]+b"\xff"+wire[10:]
    else:
        assert results["candidate"]==data
    for arm,values in times.items():
        assert len(values)==45
        assert cpu[arm] > 0
        print(profile,name,op,arm,len(src),len(results[arm]),statistics.median(values),
              sorted(values)[42],round(0.25*len(values)*1e9/sum(values),2),
              statistics.median(outer[arm]),sorted(outer[arm])[42],
              cpu[arm], exes[arm].stat().st_size,sha256(exes[arm].read_bytes()).hexdigest(),
              sha256(results[arm]).hexdigest(),sep="\t",flush=True)


if __name__=="__main__":
    if not __debug__ or cost.zlib.ZLIB_RUNTIME_VERSION!="1.3.1":
        raise SystemExit("requires assertions and zlib 1.3.1")
    print("profile fixture op arm input_bytes output_bytes p50_ns p95_ns MiB_s "
          "process_p50_ns process_p95_ns process_cpu_us_45 elf_bytes elf_sha256 output_sha256".replace(" ","\t"))
    for profile in ("-O0","-O2"):
        os.environ["GOOSE_OPT"] = profile
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            exes = {"stock": stock(work)}
            for arm in cost.ARMS[1:]:
                exes[arm] = cost.build(work,arm,base=BASE)
            for name,payload in [*cost.fixtures(),("B12",BLOCK*8)]:
                for op in ("encode","decode"):
                    measure(profile,exes,name,payload,op)
