"""Diagnostic instrumentation of GZIP. No phase clocks in the comparison binary."""
from pathlib import Path
import argparse
import os
import shutil
import statistics
import struct
import subprocess
import tempfile

from profile_gzip import wrap, BLOCK
from stream_cost import ROOT, fixtures, reference


def edit(path, old, new):
    code = path.read_text()
    assert code.count(old) == 1, old
    path.write_text(code.replace(old,new))


def instrument(work, before):
    src = work/"codecs"
    if before:
        import profile_gzip
        from gzip_native import BASE
        profile_gzip.BASE = BASE
        profile_gzip.baseline(work)
    else:
        shutil.copytree(ROOT/"src/codecs",src)
    df = src/"deflate.goose"
    crc = src/"support.goose"
    dec = src/"decode.goose"
    for file in (df,crc,dec):
        edit(file,"import std;", "import std;\nimport os;")
    wrap(df,"df_block","w, out, last","block")
    wrap(df,"df_compress","w, out, flush","match")
    wrap(df,"df_fill","w, input","fill",True)
    wrap(crc,"crc32_update","crc, p","crc",True)
    edit(dec,"fn decode(d: Decoder&","var inflate_ns: i64 = 0;\nfn decode(d: Decoder&")
    call = "let used, made, st = codecdf::inflate_read(d.reader, src[ip..], out);"
    edit(dec,call,"let tick = clock_ns();\n        "+call+"\n        inflate_ns += clock_ns()-tick;")
    driver = work/"phase.goose"
    shutil.copyfile(ROOT/"tests/stream_cost.goose",driver)
    edit(driver,"import std;", """import std;
import codecs.deflate;
import codecs.support;
var setup_ns: i64 = 0;
var buffer_ns: i64 = 0;""")
    for entry in ["encode(w,input,out);","expand(r,input,out);"]:
        code = driver.read_text()
        driver.write_text(code.replace(entry,"setup_ns = clock_ns()-start;\n            "+entry))
    edit(driver,"out.append(buf[..made]);","""let tick = clock_ns();
            out.append(buf[..made]);
            buffer_ns += clock_ns()-tick;""")
    edit(driver,"    write_stdout(msg);","""    for t in [setup_ns, codecdf::crc_ns, codecdf::match_ns, codecdf::fill_ns,
              codecdf::block_ns, codecs::inflate_ns, buffer_ns] {
        binary::write_u64le(msg,t as u64);
    }
    write_stdout(msg);""")
    subprocess.run(["./build.sh",driver],cwd=ROOT,check=True,stdout=subprocess.DEVNULL)
    return ROOT/"build/phase.elf"


def run(profile,exe):
    for fixture,data in [*fixtures(), ("B12",BLOCK*8)]:
        wire = reference("encode","gzip",data)[1]
        for op,src in (("encode",data),("decode",wire)):
            observations = []
            for i in range(24):
                reply = subprocess.check_output([exe,op,"gzip",str(len(src))],input=src,timeout=15)
                times = struct.unpack_from("<8Q",reply)
                assert times[0] >= sum(times[1:]) and times[1] and times[2]
                if op == "decode":
                    assert times[6] and times[7] and reply[64:]==data
                else:
                    assert times[3] and times[4] and times[5]
                    assert reference("decode","gzip",reply[64:])[1]==data
                if i>=3:
                    observations.append((*times,times[0]-sum(times[1:])))
            print(profile,fixture,op,*(statistics.median(col) for col in zip(*observations)),sep="\t",flush=True)


if __name__=="__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--before",action="store_true",help="instrument C68 instead of this tree")
    args = parser.parse_args()
    if not __debug__:
        raise SystemExit("assertions required")
    print("profile fixture op total_ns setup_ns crc_ns match_ns fill_ns block_ns inflate_ns buffer_ns other_ns".replace(" ","\t"))
    for profile in ("-O0","-O2"):
        os.environ["GOOSE_OPT"]=profile
        with tempfile.TemporaryDirectory() as tmp:
            run(profile,instrument(Path(tmp),args.before))
