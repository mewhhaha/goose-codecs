#!/usr/bin/env python3
"""Rotate native C stock, a prior revision and current sources.

Each revision is built by its own build.sh, so the prior arm includes the
compiler pins it shipped with. The retooled arm builds the prior sources with
the current pins, separating source changes from compiler changes. Encoded
bytes may differ between revisions. Every stream is checked by stock C.
"""
import argparse
from hashlib import sha256
import io
import math
import os
from pathlib import Path
import shutil
import statistics
import struct
import subprocess
import tarfile
import tempfile

from bench_native import ROOT, N, fixtures

BASE = "13e8c89"
ARMS = ("stock", "prior", "retooled", "current")
OBSERVATIONS = 30
WARMUPS = 3


def build_stock(folder):
    exe = folder / "stock"
    # CPPFLAGS and LDFLAGS select pinned stock libraries outside the system path.
    subprocess.run(["gcc", "-O2", "-march=native", *os.environ.get("CPPFLAGS", "").split(),
                    ROOT / "tests/stock_codecs.c", *os.environ.get("LDFLAGS", "").split(),
                    "-lz", "-lbrotlienc", "-lbrotlidec", "-lbrotlicommon", "-lzstd", "-lm",
                    "-o", exe], check=True)
    return exe


def build_goose(folder, arm, base, opt):
    tree = folder / arm
    tree.mkdir()
    if arm == "current":
        shutil.copytree(ROOT / "src", tree / "src")
    else:
        data = subprocess.check_output(["git", "archive", base, "src", "build.sh"], cwd=ROOT)
        with tarfile.open(fileobj=io.BytesIO(data)) as archive:
            archive.extractall(tree, filter="data")
    if arm != "prior":
        shutil.copy(ROOT / "build.sh", tree / "build.sh")
    # Reuse archives already downloaded. build.sh verifies their digests.
    (tree / "build").mkdir()
    for archive in (ROOT / "build").glob("*.tar.gz"):
        shutil.copy(archive, tree / "build")
    driver = tree / "src/bench_codecs.goose"
    shutil.copy(ROOT / "tests/bench_codecs.goose", driver)
    subprocess.run(["./build.sh", driver], cwd=tree, check=True, stdout=subprocess.DEVNULL,
                   env=dict(os.environ, GOOSE_OPT=opt, GOOSEW_DAEMON="0"))
    for archive in (tree / "build").glob("*.tar.gz"):
        shutil.copy(archive, ROOT / "build")
    return tree / "build/bench_codecs.elf"


def run(exe, op, codec, data, iters):
    out = subprocess.run([exe, op, codec, str(len(data)), str(iters)], input=data,
                         stdout=subprocess.PIPE, timeout=60, check=True).stdout
    return struct.unpack_from("<Q", out)[0], out[8:]


def case(label, exes, digests, fixture, plain, codec, op, iters):
    wire = run(exes["stock"], "encode", codec, plain, 1)[1]
    src = plain if op == "encode" else wire
    times = {arm: [] for arm in ARMS}
    outputs = {}
    for turn in range(-WARMUPS, OBSERVATIONS):
        first = turn % len(ARMS)
        for arm in ARMS[first:] + ARMS[:first]:
            ns, result = run(exes[arm], op, codec, src, iters)
            assert ns > 0 and result == outputs.setdefault(arm, result)
            if turn >= 0:
                times[arm].append(ns)
    for arm in ARMS:
        result = outputs[arm]
        plaintext = run(exes["stock"], "decode", codec, result, 1)[1] if op == "encode" else result
        assert plaintext == plain, (arm, codec, op, fixture)
        values = sorted(times[arm])
        print(*label, fixture, codec, op, arm, len(src), len(result),
              int(statistics.median(values)), values[math.ceil(0.95 * len(values)) - 1],
              round(N * len(values) * 1e9 / sum(values) / 1048576, 2),
              exes[arm].stat().st_size, digests[arm], sha256(result).hexdigest(),
              sep="\t", flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--base", default=BASE)
    parser.add_argument("--trials", type=int, default=3)
    parser.add_argument("--opts", default="-O0,-O2")
    parser.add_argument("--modes", default="1,12", help="in-process iterations, 1 is a fresh process")
    args = parser.parse_args()
    print("trial\topt\titers\tfixture\tcodec\top\tarm\tinput_bytes\toutput_bytes\tp50_ns\tp95_ns"
          "\tMiB_s\telf_bytes\telf_sha256\toutput_sha256", flush=True)
    with tempfile.TemporaryDirectory() as tmp:
        exes = {}
        for opt in args.opts.split(","):
            folder = Path(tmp) / opt
            folder.mkdir()
            exes[opt] = {"stock": build_stock(folder)}
            for arm in ARMS[1:]:
                exes[opt][arm] = build_goose(folder, arm, args.base, opt)
        digests = {opt: {arm: sha256(exe.read_bytes()).hexdigest() for arm, exe in arms.items()}
                   for opt, arms in exes.items()}
        for trial in range(1, args.trials + 1):
            for opt in args.opts.split(","):
                for iters in map(int, args.modes.split(",")):
                    for fixture, plain in fixtures():
                        for codec in ("gzip", "br", "zstd"):
                            for op in ("encode", "decode"):
                                case((trial, opt, iters), exes[opt], digests[opt],
                                     fixture, plain, codec, op, iters)


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("requires assertions")
    main()
