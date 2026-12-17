"""Opt-in consumer source staging. All edits live in private temporary trees."""
import hashlib
from pathlib import Path
import subprocess
import tarfile

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "build"
DD = "ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae"


def download(url, sha):
    OUT.mkdir(exist_ok=True)
    path = OUT / sha
    if not path.exists():
        tmp = path.with_suffix(".tmp")
        subprocess.run(["curl", "-fsSL", "--retry", "3", "-o", tmp, url], check=True)
        if hashlib.sha256(tmp.read_bytes()).hexdigest() != sha:
            raise SystemExit(f"unverified {url}")
        tmp.replace(path)
    if hashlib.sha256(path.read_bytes()).hexdigest() != sha:
        raise SystemExit(f"bad cached archive {path}")
    return path


def build(*paths):
    subprocess.run(["./build.sh", *paths], cwd=ROOT, timeout=180, check=True)


def decoded(mode, wire, size):
    return subprocess.check_output([OUT / "decode.elf", mode, str(len(wire)), str(size),
                                    "211", "4093"], input=wire, timeout=20)


def dd(stage, *, zstd=True):
    path = download(f"https://codeload.github.com/mewhhaha/dd/tar.gz/{DD}",
                    "abc1b96ae7ce0fb84e089784c224b0df8a245bd7c0c85ed899104c989a560f67")
    with tarfile.open(path) as a:
        a.extractall(stage, filter="data")
    src = stage / f"dd-{DD}/src"
    install_codecs(src, zstd=zstd)
    entry = src / ("dd_entry.goose" if zstd else "dd_disabled.goose")
    entry.write_text((ROOT / "integration/dd_response.goose").read_text() +
                     (ROOT / "integration/dd_entry.goose").read_text())
    return entry


def install_codecs(src, *, zstd=True):
    (src / "codecs").symlink_to(ROOT / "src/codecs")
    policy = src / "http_encoding.goose"
    old = policy.read_text()
    marker = "for i in 1..5 {"
    assert old.count(marker) == 1
    disabled = "" if zstd else " || i == codecs::ZSTD"
    policy.write_text("import codecs.http;\n" + old.replace(
        marker, marker + "\n        if !codecs::http_available(i)" + disabled + " { continue; }"))
    # Select DD's job types and encoder, leaving the thread scheduler out.
    # Exclusive stream ownership is an explicit typed argument in this host.
    encoder = src / "dd_encoding.goose"
    old = encoder.read_text()
    job = old[old.index("const ENCODE_MIN"):old.index("struct EncodingPool")]
    work = old[old.index("fn encode_work"):old.index("thread_fn encoding_worker")]
    work = work.replace("fn encode_work(", "fn encode_work<T>(").replace(
        "result: Encoded&)", "result: Encoded&, state: T&, short: bool)")
    work = work[:work.index("    let ctx")] + work[work.index("    let body"):]
    work = (work[:work.index("    let n = encoder_write")] +
            "    if short { data.resize(1); }\n"
            "    let n = codecs::write_chunk(state, body, data[..], finish);\n" +
            work[work.index("    if job.slot == ENCODE_BODY"):])
    encoder.write_text("import std;\nimport codecs.http;\nimport dd_http;\nimport http_encoding;\n" + job + work)


PEN = "0769b2421d0edd7bcc9ddb605de59efc80295119"
PEN_FILES = {
    "web_export": "81410eefcb9151ddf1d70859d7f1a90a3155016c52bab13302e88ad80f8d1722",
    "web_zip": "d1c1d8d05707e21a0d6b41b8fdfffea43ccac2148ac7c3668897efaa7fc7f002",
    "png": "6b5345f0b3d320f428afce6974751483aae82282df83e870a8849ee851245f00",
    "sha256": "ad6cab77e8184df7d7c4520f7af6fad8170f7b4f1ef9c5b49587afb0528b9d57",
    "deflate": "c10d96f1729846b3f756115d4fab0b61e92ee04883b9c3204507e46d57369f79",
    "brotli": "56fd164a9d62e347f89a2e37d1cde938eccc0a0384f8f2dcd4d8887585a23eb9",
}


def pen(stage):
    """Build the same site_file and ZIP writer with original and shared codecs."""
    base = f"https://raw.githubusercontent.com/mewhhaha/pen/{PEN}/pen-goose/src"
    tree = {k: download(f"{base}/{k}.goose", digest).read_text() for k, digest in PEN_FILES.items()}
    (stage / "sha256.goose").write_text(tree["sha256"])
    (stage / "codecs").symlink_to(ROOT / "src/codecs")
    export, zipfile, png = tree["web_export"], tree["web_zip"], tree["png"]
    common = (ROOT / "integration/pen_entry.goose").read_text()
    common += png[png.index("fn crc32_update"):png.index("fn png_write_chunk")]
    common += zipfile[zipfile.index("root struct WebZip"):zipfile.index("fn zip_open")]
    common += zipfile[zipfile.index("fn zip_write"):]
    common += export[export.index("root struct SiteHash"):export.index("fn prepare_site")]
    original = stage / "pen_original.goose"
    df, br = tree["deflate"], tree["brotli"]
    tables = "\n".join(line for line in png.splitlines() if line.startswith(("const LEN_", "const DIST_")))
    original.write_text(common + tables + "\n" + df[df.index("struct DeflateBits"):df.index("fn zlib_deflate")]
                        + br[br.index("struct BrSymbol"):])

    shared = stage / "pen_shared.goose"
    for before, after in [
        ("deflate_fixed(bytes,packed);",
         "var small = codecs::encoder(codecs::RAW);\n"
         "    if codecs::push(small,bytes,packed) != 0 || codecs::finish(small,packed) != 0 { return false; }"),
        ("var bits = DeflateBits {};", "var bits = codecs::encoder(codecs::RAW);"),
        ("var br_bits = DeflateBits {};", "var br_bits = codecs::Brotli {};"),
        ("deflate_block(bytes,packed,bits,final);",
         "if codecs::push(bits,bytes,packed) != 0 || (final && codecs::finish(bits,packed) != 0) { return false; }"),
        ("brotli_block(bytes,packed,br_bits,first,final);",
         "if codecs::push(br_bits,bytes,packed) != 0 || (final && codecs::finish(br_bits,packed) != 0) { return false; }"),
    ]:
        if common.count(before) != 1:
            raise ValueError(f"unexpected Pen source for {before}")
        common = common.replace(before, after)
    shared.write_text("import codecs.stream;\nimport codecs.brotli;\n" + common)
    return original, shared
