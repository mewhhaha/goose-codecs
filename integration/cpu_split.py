"""Diagnostic only. Measure process CPU inside DD's two real encoding owners."""
from collections import defaultdict
import os
from statistics import median
import struct
import shutil

from dd_owner import replace


def stage(linux):
    # The archived x64 runner already has getpid. Use the process
    # clock rather than elapsed time across descheduled intervals.
    build = linux/"build.py"
    code = replace(build.read_text(),'name == "gl_ignore_pipe" ||',
                   'name == "gl_cpu_ns" || name == "gl_self" || name == "gl_ignore_pipe" ||')
    pin = '    else if name == "sys_gl_pin" { process_syscall(a, 203, 3, 4); }'
    build.write_text(replace(code, pin, pin+'\n    else if name == "sys_cpu_time" { process_syscall(a, 228, 2, 2); }'))
    with (linux/"support/executor.goose").open("a") as f:
        f.write("""
extern fn sys_cpu_time(clock: i64, buf: i64[2]&) -> i64;
export fn gl_self() -> i64 { return sys_getpid(); }
export fn gl_cpu_ns() -> i64 {
    var t: i64[2] = [0;2];
    if sys_cpu_time(2,t) != 0 { host_fail(); }
    return t[0]*1000000000+t[1];
}
""")


def instrument(entry):
    import profile_gzip
    # Never instrument the checkout behind the selector symlink.
    src = entry.parent/"codecs"
    assert src.is_symlink()
    original = src.resolve()
    src.unlink()
    shutil.copytree(original, src)
    df = src/"deflate.goose"
    crc = src/"support.goose"
    profile_gzip.wrap(df, "df_block", "w, out, last", "block")
    profile_gzip.wrap(df, "df_compress", "w, out, flush", "match")
    profile_gzip.wrap(df, "df_fill", "w, input", "fill", True)
    profile_gzip.wrap(crc, "crc32_update", "crc, p", "crc", True)
    for path in (df,crc):
        path.write_text(path.read_text().replace("clock_ns()", "gl_cpu_ns()"))
    with crc.open("a") as f:
        f.write("\nextern fn gl_cpu_ns() -> i64;\n")
    service = entry.parent/"dd_encoding.goose"
    code = replace(service.read_text(), "    let ready = if job.encoder",
                   "    let start = codecdf::gl_cpu_ns();\n    let ready = if job.encoder")
    code = replace(code, "    let body = job.bytes[job.offset..];",
                   "    let setup = codecdf::gl_cpu_ns()-start;\n    let body = job.bytes[job.offset..];")
    code = replace(code, "    let n = if ready { codecs::encoder_write",
                   """    codecdf::match_ns = 0;
    codecdf::block_ns = 0;
    codecdf::fill_ns = 0;
    codecdf::crc_ns = 0;
    let begin_write = codecdf::gl_cpu_ns();\n    let n = if ready { codecs::encoder_write""")
    service.write_text(replace(code, "    if job.slot == ENCODE_BODY {", """
    let used = codecdf::gl_cpu_ns()-begin_write;
    var record: u8[>..] = [];
    record.push(255);
    put_i64_le(record,gl_self());
    put_i64_le(record,setup);
    put_i64_le(record,used);
    put_i64_le(record,if finish { -1 } else { body.len });
    put_i64_le(record,codecdf::match_ns);
    put_i64_le(record,codecdf::block_ns);
    put_i64_le(record,codecdf::fill_ns);
    put_i64_le(record,codecdf::crc_ns);
    write_stderr(record);
    if job.slot == ENCODE_BODY {""") + """
import codecs.deflate;
import codecs.support;
extern fn gl_self() -> i64;
""")


RECORD = struct.Struct("<B8q")


class Split:
    def __init__(self, output):
        self.output = output
        self.offset = 0
        self.owners = set()
        self.batches = defaultdict(list)

    def record(self, mode, clients, parent, delta, timed):
        count = 9*clients if mode == "gzip" else 0
        fd = self.output.fileno()
        size = os.fstat(fd).st_size
        raw = os.pread(fd, size-self.offset, self.offset)
        assert len(raw) == size-self.offset
        self.offset = size
        calls = []
        while raw:
            # The restored harness also traces guest creation/retirement.
            if raw.startswith((b"opened\n", b"closed\n")):
                raw = raw[7:]
                continue
            assert raw[0] == 255 and len(raw) >= RECORD.size, raw[:80]
            calls.append(RECORD.unpack_from(raw)[1:])
            raw = raw[RECORD.size:]
        assert len(calls) == count, calls
        expected = sorted(([-1]+[32768]*8)*clients) if count else []
        assert sorted(call[3] for call in calls) == expected, calls
        for pid,setup,cpu,_,*parts in calls:
            assert pid != parent and pid in delta and min(setup,cpu,*parts) >= 0
            assert sum(parts) <= cpu
            self.owners.add(pid)
        if timed:
            totals = [sum(c[k] for c in calls) for k in (1,2,4,5,6,7)]
            self.batches[mode,clients].append((parent, delta, *totals))

    def report(self, name):
        assert os.fstat(self.output.fileno()).st_size == self.offset
        assert len(self.owners) == 2, self.owners
        for (mode,clients),batches in self.batches.items():
            samples = []
            for parent,delta,setup,codec,*parts in batches:
                owner = sum(delta[pid] for pid in self.owners)
                guest = sum(delta.values()) - delta[parent] - owner
                assert 0 <= codec+setup <= owner and guest >= 0
                samples.append([v/clients/1e6 for v in (setup,codec,owner-codec-setup,guest,delta[parent],*parts,codec-sum(parts))])
            print("split",name,mode,clients,"batches",len(samples),
                  "setup, write, owner residual, guest, scheduler, match, block, fill, crc, other write CPU median ms",
                  *(round(median(group),4) for group in zip(*samples)), flush=True)
