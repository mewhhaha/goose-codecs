"""Measure live DEFLATE slots separately from the DD process tree."""
from pathlib import Path
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import zlib

import bench_gzip as bench
from bench_memory import pages, BLOCK


def build(root, control):
    root.mkdir()
    if control:
        bench.profile_gzip.BASE = "9d2b57f1edab71b953d232189c358918b91618e7"
        bench.profile_gzip.baseline(root)
    else:
        (root/"codecs").symlink_to(bench.profile_gzip.ROOT/"src/codecs")
    entry = root/"memory_owner.goose"
    shutil.copyfile(Path(__file__).with_suffix(".goose"),entry)
    subprocess.run([sys.executable,"tests/audit.py",entry],cwd=bench.profile_gzip.ROOT,check=True)
    return shutil.copyfile(bench.profile_gzip.ROOT/"build/memory_owner.elf",root/"owner.elf")


def sample(exe,name,trial):
    exe.chmod(0o700)
    readers = [zlib.decompressobj(31) for _ in range(8)]
    wires = [bytearray() for _ in readers]
    expected = bench.profile_gzip.expected()
    with subprocess.Popen([exe],stdin=subprocess.PIPE,stdout=subprocess.PIPE) as p:
        p.stdin.write(BLOCK)
        p.stdin.flush()

        def cpu():
            return time.clock_gettime_ns((~p.pid<<3)|2)

        for step in range(81):
            count,size = struct.unpack("<II",p.stdout.read(8))
            assert count==min(8,(step+8)//9) and size<=37888
            part = p.stdout.read(size)
            if step==1:
                print("admission_ns",name,trial,cpu()-start)
            if step==0 or (step<=72 and step%9==1):
                assert size==0
            else:
                index = step-73 if step>72 else (step-1)//9
                wires[index].extend(part)
                reader = readers[index]
                assert reader.decompress(part)==(b"" if step>72 else BLOCK)
                assert reader.eof==(step>72) and not reader.unused_data and not reader.unconsumed_tail
            if trial==0:
                metrics = pages(p.pid,False)
                print("slots",name,step,count,metrics[2],sum(metrics[3:5]),metrics[5])
            if step==0:
                start = cpu()
            p.stdin.write(b"\1")
            p.stdin.flush()
        assert p.wait(timeout=10)==0 and not p.stdout.read()
        assert all(w==expected for w in wires)


if __name__=="__main__":
    if not __debug__ or sys.argv[1:] not in ([],["--compare"]):
        raise SystemExit("use memory_owner.py [--compare]")
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        arms = [("current",build(root/"current",False))]
        if len(sys.argv)>1:
            arms.append(("C64",build(root/"prior",True)))
        for trial in range(31 if len(arms)>1 else 1):
            for name,exe in arms[::1 if trial%2 else -1]:
                sample(exe,name,trial)
        print("PASS",os.environ["GOOSE_OPT"])
