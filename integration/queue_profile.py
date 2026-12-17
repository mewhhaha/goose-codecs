"""Trace the real DD input and reply queues. Only used in disposable builds."""
from collections import defaultdict
import math
import os
from pathlib import Path
from statistics import median
import struct

from dd_owner import replace


def instrument(entry):
    path = entry.parent/"dd_encoding.goose"
    code = replace(path.read_text(), "struct EncodeFrame {", "struct EncodeFrame {\n    sent: i64 = 0,")
    code = replace(code, "struct WireFrame {", """struct WireFrame {
    sent: i64 = 0, received: i64 = 0, ready: i64 = 0, size: i64 = 0,""")
    code = replace(code, "    send_frame(id%2,frame);", "    frame.sent = clock_ns();\n    send_frame(id%2,frame);")
    code = replace(code, "        let result = run_frame(slots[i],state,i,pool,frame);", """        let received = clock_ns();
        let size = frame.job.bytes.len;
        var result = run_frame(slots[i],state,i,pool,frame);
        result.sent = frame.sent;
        result.received = received;
        result.size = size;
        result.ready = clock_ns();""")
    code = replace(code, "        if f.id > 0 && receive_wire", """        let end = clock_ns();
        var record: u8[>..] = [];
        record.push(253);
        put_i64_le(record,f.id);
        put_i64_le(record,f.step);
        put_i64_le(record,f.size);
        put_i64_le(record,f.bytes.len);
        put_i64_le(record,f.received-f.sent);
        put_i64_le(record,f.ready-f.received);
        put_i64_le(record,end-f.ready);
        write_stderr(record);
        if f.id > 0 && receive_wire""")
    path.write_text(code)


def sample(pids):
    # CPU run delay, context switches and faults for the same stable processes.
    result = []
    for pid in pids:
        proc = Path("/proc")/str(pid)
        run,delay,slices = map(int,(proc/"schedstat").read_text().split())
        fields = (proc/"stat").read_text().rsplit(")",1)[1].split()
        result.append((delay,slices,int(fields[7]),int(fields[9])))
    return tuple(map(sum, zip(*result)))


FRAME = struct.Struct("<B7q")


class Queue:
    def __init__(self, output):
        self.output = output
        self.offset = 0
        self.frames = defaultdict(list)
        self.stats = defaultdict(list)
        self.last = [0]*16

    def record(self, mode, clients, timed, changes):
        fd = self.output.fileno()
        end = os.fstat(fd).st_size
        data = os.pread(fd,end-self.offset,self.offset)
        assert len(data) == end-self.offset
        self.offset = end
        frames = []
        while data:
            if data.startswith((b"opened\n",b"closed\n")):
                data = data[7:]
                continue
            assert len(data) >= FRAME.size, data[:50]
            marker,seq,step,size,wire,*times = FRAME.unpack_from(data)
            data = data[FRAME.size:]
            assert marker == 253 and step == 0 and seq > self.last[seq%16]
            self.last[seq%16] = seq
            assert 0 < wire <= 49152 and min(times) >= 0
            frames.append((size,wire,*times))
        expected = clients if mode == "gzip" else 0
        assert sorted(row[0] for row in frames) == [0]*expected+[32768]*(8*expected), frames
        assert sum(row[1] for row in frames) == expected*262358
        assert min(changes) >= 0
        if timed:
            self.frames[mode,clients].extend(frames)
            self.stats[mode,clients].append([x/clients for x in changes])

    def report(self, name):
        assert os.fstat(self.output.fileno()).st_size == self.offset
        for key,stats in self.stats.items():
            frames = self.frames[key]
            mode,clients = key
            wait,slices,minor,major = map(median,zip(*stats))
            assert slices > 0, "missing process schedstat"
            print("scheduler",name,mode,clients,"batches",len(stats),
                  "median run delay ms, slices, minor and major faults per request",
                  round(wait/1e6,4),slices,minor,major,flush=True)
            if mode == "identity":
                continue
            sizes,wire,*phases = zip(*frames)
            count = len(stats)*clients
            print("transfer",name,clients,"frames",len(frames),"payload bytes per request",
                  sum(sizes)/count,sum(wire)/count,"input, work, reply p50/p95 us",
                  *[(round(median(v)/1000,2),round(sorted(v)[math.ceil(.95*len(v))-1]/1000,2))
                    for v in phases],flush=True)
