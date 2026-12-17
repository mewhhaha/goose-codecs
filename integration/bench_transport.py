"""Whole HTTP exchanges on the stock DD server and staged Scriptw process pool."""
import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import hashlib
import http.client
import json
import math
import os
from pathlib import Path
import secrets
import socket
import statistics
import subprocess
import tarfile
import tempfile
import time

from consumer import DD, download
from test_transport import decode, MODES, prerequisites, stage

# Optional reuse of this exact independent Debian 13 stock server build.
STOCK_SHA = "38ab9ebcaff9c8696d4026b0a59167ed4518f2dcd498faa689808e5cb3a86179"
CLIENTS = 2
TURNS = 8
TRIALS = 3


def reference(work, cached):
    if cached:
        if hashlib.sha256(cached.read_bytes()).hexdigest() != STOCK_SHA:
            raise SystemExit("unexpected stock binary. Omit --oracle to rebuild from pinned sources")
        return cached.resolve()
    # Independent, unmodified DD tree. This build and its compiler have
    # no path into either the candidate source generation or linker.
    archive = download(f"https://codeload.github.com/mewhhaha/dd/tar.gz/{DD}",
                       "abc1b96ae7ce0fb84e089784c224b0df8a245bd7c0c85ed899104c989a560f67")
    with tarfile.open(archive) as tar:
        tar.extractall(work, filter="data")
    root = work / f"dd-{DD}"
    # DD build.sh checks its own Scriptw archive. Supply the pinned goosew.
    env = dict(os.environ, GOOSEW_DAEMON="0", DD_BUILD_NATIVE_GUEST="0",
               CC="gcc", DD_FAST="0")
    pkg = "goose-to-wasm-v2026.6-2-linux-x64"
    tools = download(f"https://github.com/mewhhaha/goose-to-wasm/releases/download/v2026.6-2/{pkg}.tar.gz",
                     "657e8b1a0c5cda9d3ee6511df7162bd46efd991dbfda9a17d563f0ebea4c1228")
    with tarfile.open(tools) as tar:
        tar.extractall(work, filter="data")
    env["GOOSEW"] = str(work / pkg / "bin/goosew")
    subprocess.run(["./build.sh", "server"], cwd=root, env=env, check=True, timeout=900)
    exe = root / "out/dd_server"
    print("stock SHA256", hashlib.sha256(exe.read_bytes()).hexdigest(), flush=True)
    return exe


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def control(port, method, path, headers=None, body=b""):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    try:
        conn.request(method, path, body, headers or {})
        res = conn.getresponse()
        return res.status, res.read()
    finally:
        conn.close()


@contextmanager
def stock(exe, guest, *, scriptw=False):
    # Exercise the selected DD worker deployment in a disposable local DB.
    # No persistent config, repository credentials or external listener.
    with tempfile.TemporaryDirectory() as tmp:
        token = secrets.token_hex(20)
        pub, priv = free_port(), free_port()
        while pub == priv:
            priv = free_port()
        args = [exe, "--bind-public-addr", f"127.0.0.1:{pub}",
                "--bind-private-addr", f"127.0.0.1:{priv}", "--private-token", token,
                "--public-base-domain", "example.com", "--data-dir", Path(tmp) / "data"]
        env = {"DD_SCRIPTW_NATIVE": "0", "PATH": os.environ["PATH"]}
        if scriptw:
            env.update(DD_SCRIPTW_IDLE_MS="0", DD_SCRIPTW_THREADS="1", DD_SCRIPTW_TIMEOUT_MS="12000")
        with subprocess.Popen(args, cwd=tmp, env=env) as p:
            try:
                for _ in range(160):
                    if p.poll() is not None:
                        raise RuntimeError("stock DD exited during start")
                    try:
                        if control(priv, "GET", "/readyz")[0] == 200:
                            break
                    except OSError:
                        pass
                    time.sleep(.05)
                else:
                    raise TimeoutError("stock DD readiness")
                obj = {"name": "fixture", "source": "", "assets": [], "temporary": False,
                       "config": {"public": True, "cache": {"enabled": False}, "bindings": []},
                       "server_modules": [{"path": "worker.wasm", "type": "CompiledWasm",
                                           "content_base64": base64.b64encode(guest).decode()}]}
                if scriptw:
                    obj["source"] = guest.decode()
                    obj["config"]["runtime"] = "scriptw"
                    obj["server_modules"] = []
                status, body = control(priv, "POST", "/v1/deploy",
                                       {"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
                                       json.dumps(obj).encode())
                if status != 200:
                    raise RuntimeError((status, body[:200]))
                yield pub
                assert p.poll() is None
            finally:
                if p.poll() is None:
                    p.terminate()
                try:
                    p.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    p.kill()
                    raise


def trial(pool, sockets, port, mode, packet, plain):
    # Include connect, request, response headers and complete wire body.
    # Decode and verify outside timing. Every HTTP connection is fresh.
    def client():
        samples = []
        for _ in range(TURNS):
            start = time.perf_counter()
            wire = sockets.exchange(port, packet, mode)
            samples.append((time.perf_counter()-start, wire))
        return samples

    start = time.perf_counter()
    batches = [pool.submit(client) for _ in range(CLIENTS)]
    values = [pair for batch in batches for pair in batch.result(timeout=60)]
    elapsed = time.perf_counter() - start
    for _, wire in values:
        assert decode(wire, mode) == plain
    return elapsed, values


def compare(candidate, oracle, src, transport, sockets):
    body = (src / "dd_web_runtime.js").read_bytes()[:49152]
    assert len(body) == 49152
    plain = transport.expected(body)
    guest = transport.guest(src)
    modes = ("identity", *MODES)
    count = (1 + CLIENTS*TURNS*TRIALS)*len(modes)
    print("guest SHA256", hashlib.sha256(guest).hexdigest(), "affinity", sorted(os.sched_getaffinity(0)))
    print("side mode payload_B decoded_MiB/s p50_ms p95_ms")
    with stock(oracle, guest) as ref, sockets.serve(candidate, count) as (target, stats), \
            ThreadPoolExecutor(CLIENTS) as pool:
        for mode in modes:
            packet = sockets.request(body, mode)
            runs = {"stock": [], "staged": []}
            servers = [("stock", ref), ("staged", target)]
            for _, port in servers:
                assert decode(sockets.exchange(port, packet, mode), mode) == plain
            for i in range(TRIALS):
                for name, port in servers[::1 if i % 2 == 0 else -1]:
                    runs[name].append(trial(pool, sockets, port, mode, packet, plain))
            for name, samples in runs.items():
                seconds = statistics.median(elapsed for elapsed, _ in samples)
                durations = sorted(t*1000 for _, batch in samples for t, _ in batch)
                sizes = {len(wire) for _, batch in samples for _, wire in batch}
                assert len(sizes) == 1
                mib = len(plain)*TURNS*CLIENTS/1048576
                print(name, mode, sizes.pop(), f"{mib/seconds:.2f}",
                      f"{statistics.median(durations):.2f}",
                      f"{durations[math.ceil(len(durations)*.95)-1]:.2f}", flush=True)
    assert not any(stats[k] for k in ("aborted", "expired", "cancelled", "rejected", "stale")), stats
    print(stats)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("checkout")
    parser.add_argument("--oracle", type=Path)
    args = parser.parse_args()
    if not __debug__:
        raise SystemExit("assertions required")
    prerequisites(args.checkout)
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        audit, entry, transport, sockets = stage(work / "candidate", args.checkout)

        def exercise(elf):
            oracle = reference(work / "reference", args.oracle)
            compare(elf, oracle, entry.parent, transport, sockets)

        audit.audit(entry, exercise)
