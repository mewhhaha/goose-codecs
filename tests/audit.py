"""Trace an actual cold CLI and driver build with native inputs forbidden."""
from pathlib import Path
import os
import re
import struct
import sys
import subprocess
import tempfile
import time

root = Path(__file__).resolve().parents[1]
targets = sys.argv[1:] or ["encode", "frames", "decode"]
tools = {"build.sh", "bash", "dirname", "uname", "mkdir", "mktemp", "sha256sum", "tar",
         "gzip", "goosew", "wtime-aot", "rm", "curl", "mv",
         "grep", "ln", "sed"}
with tempfile.TemporaryDirectory() as work:
    log = Path(work) / "trace"
    started = time.monotonic()
    subprocess.run(["strace", "-f", "-qq", "-s", "1024", "-e",
                    "trace=execve,execveat,open,openat,openat2", "-o", log,
                    "./build.sh", *targets], cwd=root, check=True, timeout=180,
                   env=dict(os.environ, GOOSEW_DAEMON="0", XDG_CACHE_HOME=work))
    elapsed = time.monotonic() - started
    seen = set()
    for line in log.read_text().splitlines():
        if "execveat(" in line or re.search(r'\bopen(?:at2?)?\(.*"[^"]+\.(?:a|o|obj|c|cc|cpp|s|S)"', line):
            raise SystemExit(f"unexpected native build input: {line}")
        executable = re.search(r'\bexecve\("([^"]+)"', line)
        if executable:
            seen.add(Path(executable[1]).name)
    if seen - tools or not {"goosew", "wtime-aot"} <= seen:
        raise SystemExit(f"unexpected tool set {sorted(seen)}")
    print(f"cold traced build {elapsed:.3f}s, tools {sorted(seen)}")

for target in targets:
    stem = Path(target).stem
    path = root / "build" / stem
    wasm = path.with_suffix(".wasm").read_bytes()
    elf = path.with_suffix(".elf").read_bytes()
    if wasm[:8] != b"\0asm\1\0\0\0" or elf[:6] != b"\x7fELF\x02\x01":
        raise SystemExit(f"unexpected artifacts for {path}")
    offset, = struct.unpack_from("<Q", elf, 32)
    size, count = struct.unpack_from("<HH", elf, 54)
    types = {struct.unpack_from("<I", elf, offset+i*size)[0] for i in range(count)}
    if 1 not in types or not types.isdisjoint({2, 3}):
        raise SystemExit(f"invalid or dynamic artifact {path}")
    print(stem, len(wasm), "Wasm bytes,", len(elf), "ELF bytes")
