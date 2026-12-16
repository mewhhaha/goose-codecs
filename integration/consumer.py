"""Opt-in consumer source staging. All edits live in private temporary trees."""
import hashlib
from pathlib import Path
import shutil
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


def dd(stage):
    path = download(f"https://codeload.github.com/mewhhaha/dd/tar.gz/{DD}",
                    "abc1b96ae7ce0fb84e089784c224b0df8a245bd7c0c85ed899104c989a560f67")
    with tarfile.open(path) as a:
        a.extractall(stage, filter="data")
    src = stage / f"dd-{DD}/src"
    (src / "codecs").symlink_to(ROOT / "src/codecs")
    policy = src / "http_encoding.goose"
    old = policy.read_text()
    marker = "for i in 1..5 {"
    assert old.count(marker) == 1
    policy.write_text("import codecs.http;\n" + old.replace(
        marker, marker + "\n        if !codecs::http_available(i) { continue; }"))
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
    entry = src / "dd_entry.goose"
    shutil.copyfile(ROOT / "integration/dd_entry.goose", entry)
    return entry
