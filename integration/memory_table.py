"""Convert two completed bench_memory logs into aligned process-tree samples."""
import csv
from pathlib import Path
import sys


def read(path,profile):
    lines = path.read_text().splitlines()
    assert lines[-1]=="PASS 522"
    header, = [line.split() for line in lines if line.startswith("C64 ")]
    assert header[1]==profile
    rows = {}
    for line in lines:
        if not line.startswith("sample "):
            continue
        _,mode,batch,arm,role,*fields = line.split()
        record = rows.setdefault((mode,int(batch),arm),{})
        assert role not in record and len(fields)==11
        record[role] = list(map(int,fields))
    stages = {"ready","sentinel","identity-first","gzip-first","identity-drained","gzip-drained"}
    keys = [(s,0) for s in stages]+[(s,b) for s in ("identity","gzip")
                                      for b in range(1,131) if (b-1)%26 in (0,1,7,13,19,25)]
    assert set(rows)=={(*k,arm) for k in keys for arm in ("C64","stock")}
    for (stage,batch,arm),roles in rows.items():
        assert set(roles)==({"server"} if arm=="stock" else {"loop","guest0","guest1","owner0","owner1"})
        data = list(roles.values())
        assert len({r[0] for r in data})==1
        _,threads,rss,pss,clean,dirty,anon,file,shmem,exe_file,exe_other = map(sum,zip(*data,strict=True))
        assert clean+dirty<=pss<=rss and threads>=len(data)
        assert all((min(r[-2:])>=0)==(stage in stages) for r in data)

        def group(kind):
            members = [r for role,r in roles.items() if role.startswith(kind)]
            if not members:
                return ["NA"]*3
            return [sum(r[3] for r in members),sum(r[4]+r[5] for r in members),sum(r[6] for r in members)]

        yield [profile,stage,batch,arm,len(data),threads,rss,pss,1024*(clean+dirty),anon,file,shmem,
               exe_file if batch==0 else "NA",exe_other if batch==0 else "NA",data[0][0],
               *group("loop"),*group("guest"),*group("owner")]


if __name__=="__main__":
    if not __debug__ or len(sys.argv)!=3:
        raise SystemExit("use memory_table.py FAST_LOG RELEASE_LOG > C65.tsv")
    result = [row for path,opt in zip(sys.argv[1:],("-O0","-O2"),strict=True) for row in read(Path(path),opt)]
    tsv = csv.writer(sys.stdout,delimiter="\t",lineterminator="\n")
    tsv.writerow(["profile","stage","batch","arm","processes","threads","rss_kib","pss_kib","private_bytes",
                  "anon_pss_kib","file_pss_kib","shmem_pss_kib","file_exec_pss_kib","other_exec_pss_kib","scan_ns",
                  *(role+"_"+metric+"_kib" for role in ("loop","guest","owner") for metric in ("pss","private","anon_pss"))])
    tsv.writerows(result)
