#!/usr/bin/env python3
"""Rotated benchmark of goose-codecs vs native C stock (zlib, libbrotli, libzstd)."""
import argparse
import os
from pathlib import Path
import random
import shutil
import statistics
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
N = 262144


def fixtures():
    pattern = b'{"ok":true,"route":"/api/v1/items","title":"Sample product","id":'
    body = b"".join(pattern + str(i).encode() + b"}\n" for i in range(4096))
    yield "jsonl", body[:N]
    yield "runs", (b"\x00" * 4096 + b"abc" * 4096) * 16
    yield "text", (b"customer: ordinary item\n" * 12000)[:N]
    yield "random", random.Random(8878).randbytes(N)
    # B12: 8x identical 32 KiB compressible/mixed block
    b12_block = bytes((i * 73 + (i >> 3) * 19 + (i ^ (i >> 5))) & 255 for i in range(32768))
    yield "b12", b12_block * 8


def build_binaries(work, opt, driver_name="bench_codecs.goose"):
    stock = work / "stock_codecs"
    subprocess.run(
        ["gcc", "-O2", "-march=native", str(ROOT / "tests/stock_codecs.c"),
         "-lz", "-lbrotlienc", "-lbrotlidec", "-lzstd", "-o", str(stock)],
        check=True,
    )
    stage = work / "goose_stage"
    stage.mkdir()
    shutil.copytree(ROOT / "src/codecs", stage / "codecs")
    driver = stage / driver_name
    shutil.copyfile(ROOT / "tests" / driver_name, driver)
    env = dict(os.environ, GOOSE_OPT=opt, GOOSEW_DAEMON="0")
    subprocess.run([str(ROOT / "build.sh"), str(driver)], cwd=ROOT, env=env, check=True)
    stem = Path(driver_name).stem
    goose = work / "goose_codecs.elf"
    shutil.copyfile(ROOT / f"build/{stem}.elf", goose)
    goose.chmod(0o755)
    return stock, goose


def run_one(exe, op, codec, data, iters=1):
    cmd = [str(exe), op, codec, str(len(data))]
    if iters > 1:
        cmd.append(str(iters))
    out = subprocess.check_output(cmd, input=data, timeout=60)
    (ns,) = struct.unpack_from("<Q", out)
    return ns, out[8:]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--trials", type=int, default=15)
    ap.add_argument("--iters", type=int, default=None, help="In-process iterations per trial (1 = cold single-shot)")
    ap.add_argument("--cold", action="store_true", help="Alias for --iters 1 (cold single-shot)")
    ap.add_argument("--driver", default="bench_codecs.goose", choices=["bench_codecs.goose", "stream_cost.goose"])
    ap.add_argument("--opt", default="-O2")
    ap.add_argument("--codecs", default="gzip,br,zstd")
    ap.add_argument("--fixtures", default="jsonl,runs,text,random,b12")
    args = ap.parse_args()
    if args.cold:
        if args.iters is not None and args.iters != 1:
            ap.error("--cold conflicts with --iters != 1")
        args.iters = 1
    elif args.iters is None:
        args.iters = 12
    if args.driver == "stream_cost.goose":
        args.iters = 1
    want_codecs = args.codecs.split(",")
    want_fixtures = set(args.fixtures.split(","))

    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        stock, goose = build_binaries(work, args.opt, args.driver)
        mode = f"warm x{args.iters}" if args.iters > 1 else "cold 1-shot"
        print(f"=== goose-codecs ({args.opt}, {args.driver}, {mode}) vs Native C Stock (zlib/libbrotli/libzstd), {args.trials} rotated trials ===")
        print(f"{'Case':<22} {'Wire S/G':>15} {'Stock p50':>10} {'Goose p50':>10} {'Goose p95':>10} {'MiB/s S/G':>14} {'Ratio':>8} {'Verdict':>7}")
        wins = 0
        total = 0
        for fname, plain in fixtures():
            if fname not in want_fixtures:
                continue
            for codec in want_codecs:
                _, stock_wire = run_one(stock, "encode", codec, plain)
                for op in ("encode", "decode"):
                    src = plain if op == "encode" else stock_wire
                    stimes, gtimes = [], []
                    sres = gres = None
                    for turn in range(-2, args.trials):
                        order = ("stock", "goose") if turn % 2 == 0 else ("goose", "stock")
                        for arm in order:
                            ns, res = run_one(stock if arm == "stock" else goose, op, codec, src, args.iters)
                            if arm == "stock":
                                if sres is None:
                                    sres = res
                                else:
                                    assert res == sres
                                if turn >= 0:
                                    stimes.append(ns)
                            else:
                                if gres is None:
                                    gres = res
                                else:
                                    assert res == gres
                                if turn >= 0:
                                    gtimes.append(ns)
                    # Cross-verify correctness!
                    if op == "encode":
                        _, dec = run_one(stock, "decode", codec, gres)
                        assert dec == plain, f"Stock failed to decode Goose {codec} {fname}!"
                    else:
                        assert gres == plain, f"Goose failed to decode Stock {codec} {fname}!"

                    sp50 = statistics.median(stimes) / 1e6
                    gp50 = statistics.median(gtimes) / 1e6
                    gp95 = sorted(gtimes)[min(len(gtimes) - 1, int(len(gtimes) * 0.95))] / 1e6
                    smibs = (len(plain) / 1048576.0) / (sp50 / 1000.0)
                    gmibs = (len(plain) / 1048576.0) / (gp50 / 1000.0)
                    ratio = gp50 / sp50
                    verdict = "WIN" if gp50 <= sp50 else "SLOWER"
                    if verdict == "WIN":
                        wins += 1
                    total += 1
                    wire_col = f"{len(sres)}/{len(gres)}" if op == "encode" else f"{len(src)}"
                    print(f"{codec+'_'+op+'_'+fname:<22} {wire_col:>15} {sp50:8.3f}ms {gp50:8.3f}ms {gp95:8.3f}ms {smibs:6.0f}/{gmibs:<6.0f} {ratio:7.2f}x {verdict:>7}")
        print(f"Summary: {wins}/{total} beating native C stock")


if __name__ == "__main__":
    main()
