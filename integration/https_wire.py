"""Replay C34 raw DD records through the pinned HTTPS worker and its TLS peer."""
import base64
from hashlib import sha256
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile

HTTPS = "cdda603a3af6a16af31473a23447cce24f683f72"


def verify(root, records, profile):
    tools = root / "build/tools"
    os.environ["PATH"] = os.pathsep.join(map(str, [
        tools / "goose-to-wasm-v2026.6-5-linux-x64/bin", tools, os.environ["PATH"]]))
    subprocess.run(["sh", "scripts/toolchain.sh"], cwd=root, check=True, timeout=240)
    sys.path.insert(0, str(root / "tests/dd"))
    from compare import build, build_reference, certificates, worker
    import peer
    binary = build(profile)
    dynamic = subprocess.check_output(["readelf", "-l", "-d", binary])
    assert b"INTERP" not in dynamic and b"DYNAMIC" not in dynamic and b"NEEDED" not in dynamic
    build_reference()  # Separate libcurl process. The candidate must leave it idle.
    certificates(root)
    data = (records / "manifest.json").read_bytes()
    assert sha256(data).hexdigest() == "f9e9906c1029b1414eea2eaf90296f533bd44f9e4917bddac6c76ac7b26dce31"
    manifest = json.loads(data)
    assert manifest["version"] == 1
    pending = {(r, m) for r in ("stream", "bulk", "broken")
               for m in ("identity", "gzip", "deflate", "br", "zstd")}
    for item in manifest["records"]:
        route, mode = item["route"], item["coding"]
        pending.remove((route, mode))
        assert item["file"] == f"{route}.{mode}.http"
        wire = (records / item["file"]).read_bytes()
        assert sha256(wire).hexdigest() == item["wire_sha256"]
        assert item["complete"] == (route != "broken")
        if item["complete"]:
            result = worker(binary, root, wire, mode="goose-coded")
            assert result["status"] == 200
            assert result == worker(binary, root, wire, mode="decode"), (route, mode)
            assert sha256(base64.b64decode(result["body_b64"], validate=True)).hexdigest() == item["decoded_sha256"]
            assert all(k.lower() not in ("content-encoding", "content-length") for k, v in result["headers"])
            if route == "stream":
                assert ["x-stream", "yes"] in result["headers"]
        else:
            # Select the existing peer's partial-record close behavior.
            peer.PARTIAL = wire
            result = worker(binary, root, wire, mode="goose-coded")
            assert result == {"error": "incomplete response"}, result
        print(profile, route, mode, result.get("error", "ok"), flush=True)
    assert not pending


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 4 or sys.argv[3] not in ("fast", "release"):
        raise SystemExit("REQUIRED usage: python3 integration/https_wire.py ../goose-https RECORDS fast|release")
    with tempfile.TemporaryDirectory() as tmp:
        archive = subprocess.check_output(["git", "-C", sys.argv[1], "archive", HTTPS])
        with tarfile.open(fileobj=io.BytesIO(archive)) as data:
            data.extractall(tmp, filter="data")
        verify(Path(tmp), Path(sys.argv[2]).resolve(), sys.argv[3])
