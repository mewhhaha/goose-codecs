"""Check a detached distribution and an application outside its tree."""
import hashlib
import io
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zlib

import brotli
import zstandard

ROOT = Path(__file__).resolve().parents[1]
DOCS = {"README.md","SPEC.md","READINESS.md","THIRD_PARTY.md"}
LICENSES = {"go-zstd-BSD","google-brotli-MIT","goose-compress-APACHE-2.0",
            "kaitk-goose-compress-MIT","pen-MIT"}
APP = """import std;
import os;
import codecs.stream;
fn main() {
    var state = codecs::encoder(codecs::GZIP);
    var out: u8[>..] = [];
    assert(codecs::push(state,"first",out) == 0);
    assert(codecs::flush(state,out) == 0);
    write_stdout(out);
    out.clear();
    assert(codecs::push(state,"second",out) == 0);
    assert(codecs::finish(state,out) == 0);
    write_stdout(out);
}
"""


def check(root):
    def pack():
        return subprocess.check_output([sys.executable,ROOT/"package.py"],cwd=root)
    # Exercise package input checks without touching checkout files.
    bad = root/"bad"
    bad.mkdir()
    shutil.copy2(ROOT/"package.py",bad)
    payload = root/"payload"
    payload.write_text("fixture")
    (bad/"symlink").symlink_to(payload)
    os.link(payload,bad/"hardlink")
    for name in ("symlink","hardlink","../payload",str(payload),"hardlink\nhardlink"):
        (bad/"PACKAGE").write_text(name+"\n")
        reject = subprocess.run([sys.executable,bad/"package.py"],cwd=root,capture_output=True)
        assert reject.returncode != 0 and b"ValueError" in reject.stderr
    data = pack()
    assert data == pack()
    expected = DOCS | {"build.sh"} | {"licenses/"+name for name in LICENSES}
    expected.update(str(p.relative_to(ROOT)) for p in (ROOT/"src").rglob("*.goose"))
    expected.update({"src/codecs/br/dictionary.bin","src/codecs/br/tables.bin"})
    dist = root/"dist"
    with tarfile.open(fileobj=io.BytesIO(data),mode="r:gz") as tar:
        assert tar.getnames() == sorted(expected)
        for f in tar:
            assert f.isfile() and f.mtime == f.uid == f.gid == 0
            assert f.mode == (0o755 if f.name == "build.sh" else 0o644)
            assert tar.extractfile(f).read() == (ROOT/f.name).read_bytes()
        tar.extractall(dist,filter="data")
    app = root/"app"
    shutil.copytree(dist/"src/codecs",app/"codecs")
    (app/"consumer.goose").write_text(APP)
    build = dist/"build"
    build.mkdir()
    for f in (ROOT/"build").glob("?"*64+".tar.gz"):
        if f.name[:4] in ("657e","a644"):
            shutil.copy2(f,build)
    # The test harness is separate from the distribution.
    (dist/"tests").mkdir()
    shutil.copy2(ROOT/"tests/audit.py",dist/"tests")
    subprocess.run([sys.executable,dist/"tests/audit.py","encode","frames","decode",
                    app/"consumer.goose"],cwd=root,check=True)
    wire = subprocess.check_output([build/"consumer.elf"],cwd=root,timeout=10)
    flush = wire.index(b"\x00\x00\xff\xff")+4
    obj = zlib.decompressobj(31)
    assert obj.decompress(wire[:flush]) == b"first" and not obj.eof
    assert obj.decompress(wire[flush:]) == b"second" and obj.eof and not obj.unused_data
    body = bytes(range(251))*171
    for fmt in ("raw","gzip","zlib","br","zstd"):
        wire = subprocess.check_output([build/"encode.elf",fmt],input=body,timeout=10,cwd=root)
        if fmt == "br":
            assert brotli.decompress(wire) == body
            stock = brotli.compress(body)
        elif fmt == "zstd":
            assert zstandard.ZSTD_VERSION == (1,5,7)
            assert zstandard.ZstdDecompressor().decompress(wire,max_output_size=len(body)) == body
            stock = zstandard.ZstdCompressor().compress(body)
        else:
            bits = dict(raw=-15,gzip=31,zlib=15)[fmt]
            assert zlib.decompress(wire,bits) == body
            stock = zlib.compress(body,wbits=bits)
        for size in (len(body),len(body)-1):
            result = subprocess.run([build/"decode.elf",fmt,str(len(stock)),str(size),"7","127"],
                                    input=stock,cwd=root,timeout=10,capture_output=True)
            if size == len(body):
                assert result.returncode == 0 and result.stdout == body,fmt
            else:
                assert result.returncode == 7 and len(result.stdout) <= size,(fmt,result.returncode)
    print("PASS package",hashlib.sha256(data).hexdigest(),len(data),"bytes, detached app and five formats")


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("assertions required")
    with tempfile.TemporaryDirectory() as tmp:
        check(Path(tmp))
