"""Require a decodable prefix before sending another chunk to the native host."""
import random
import signal
import struct
import subprocess
from pathlib import Path

import brotli
import zlib
from test_stream import BR, MODES, OUT, WINDOWS


def request(proc, op, data=b""):
    proc.stdin.write(struct.pack("<cI", op, len(data)) + data)
    proc.stdin.flush()
    status, n = struct.unpack("<iI", proc.stdout.read(8))
    if status != 0 or n > 100000:
        raise AssertionError((status, n))
    result = proc.stdout.read(n)
    if len(result) != n:
        raise AssertionError("short output")
    return result


def verify(kind):
    reader = brotli.Decompressor() if kind == BR else zlib.decompressobj(WINDOWS[kind])
    with subprocess.Popen([OUT / "frames.elf"], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
        try:
            proc.stdin.write(bytes([kind, 4]))
            noise = random.Random(2026).randbytes(65536)
            for i in range(512):
                data = noise if i % 2 else b"q" * 65536
                wire = request(proc, b"P", data) + request(proc, b"F")
                if kind == BR:
                    plain = reader.process(wire)
                    while more := reader.process(b""):
                        plain += more
                else:
                    plain = reader.decompress(wire)
                if plain != data:
                    raise AssertionError(f"undecodable prefix at {i}")
            end = request(proc, b"E")
            if kind == BR:
                valid = not reader.process(end) and reader.is_finished()
            else:
                valid = not reader.decompress(end) and reader.eof and not reader.unused_data
            if not valid:
                raise AssertionError("stream did not end cleanly")
            status = Path(f"/proc/{proc.pid}/status").read_text()
            peak = int(status.split("VmHWM:")[1].split()[0])
            print(kind, "32 MiB streamed, peak KiB", peak)
            if peak > 24576:
                raise AssertionError("encoder process exceeded 24 MiB resident budget")
            proc.stdin.close()
            if proc.wait(timeout=2):
                raise AssertionError("driver failed")
        finally:
            if proc.poll() is None:
                proc.kill()


if __name__ == "__main__":
    signal.alarm(120)
    for mode in MODES.values():
        verify(mode)
