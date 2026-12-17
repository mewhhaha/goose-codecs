"""Write the private source distribution to stdout from listed inputs only."""
import gzip
import io
from pathlib import Path
import sys
import tarfile


def package(dest):
    root = Path(__file__).resolve().parent
    names = (root/"PACKAGE").read_text().splitlines()
    if len(set(names)) != len(names):
        raise ValueError("duplicate package entry")
    with gzip.GzipFile(filename="", fileobj=dest, mode="wb", mtime=0) as gz:
        with tarfile.open(fileobj=gz, mode="w|", format=tarfile.USTAR_FORMAT) as archive:
            for name in sorted(names):
                if Path(name).is_absolute() or ".." in Path(name).parts:
                    raise ValueError("unsafe package entry")
                path = root/name
                if path.resolve() != path or not path.is_file() or path.stat().st_nlink != 1:
                    raise ValueError(f"expected ordinary file {name}")
                if name.startswith("src/") and not (name.endswith(".goose") or
                        name in ("src/codecs/br/dictionary.bin","src/codecs/br/tables.bin")):
                    raise ValueError(f"unexpected source payload {name}")
                data = path.read_bytes()
                entry = tarfile.TarInfo(name)
                entry.size = len(data)
                entry.mode = 0o755 if name == "build.sh" else 0o644
                archive.addfile(entry, io.BytesIO(data))


if __name__ == "__main__":
    package(sys.stdout.buffer)
