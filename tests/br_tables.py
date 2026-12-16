"""Reproduce RFC tables from a local Google Brotli v1.2.0 checkout."""
import ast
from pathlib import Path
import re
import subprocess
import sys

PIN = "028fb5a23661f123017c060daa546b55cf4bde29"
OUT = Path(__file__).resolve().parents[1] / "src/codecs/br"


def source(name):
    return subprocess.check_output(["git", "-C", sys.argv[1], "show", PIN+":c/common/"+name])


def array(s, name):
    raw = s.split(name, 1)[1].split("{", 1)[1].split("}", 1)[0]
    return re.sub(r"/\*.*?\*/", "", raw, flags=re.S)


def values(text):
    return bytes(int(i.strip(), 0) for i in text.split(",") if i.strip())


def tables():
    text = source("transform.c").decode()
    enums = dict(re.findall(r"(BROTLI_TRANSFORM_\w+) = (\d+)", source("transform.h").decode()))
    raw = array(text, "kTransformsData[]")
    transforms = values(re.sub(r"BROTLI_TRANSFORM_\w+", lambda m: enums[m[0]], raw))
    prefix = re.sub(r"/\*.*?\*/", "", text.split("kPrefixSuffix[217] =", 1)[1].split(";", 1)[0], flags=re.S)
    strings = ast.literal_eval("(" + prefix + ")").encode("latin1") + b"\x00"
    positions = values(array(text, "kPrefixSuffixMap[50]"))
    contexts = values(array(source("context.c").decode(), "_kBrotliContextLookupTable[2048]"))
    assert tuple(map(len, (transforms, strings, positions, contexts))) == (363, 217, 50, 2048)
    return transforms + strings + positions + contexts


if __name__ == "__main__":
    for name, data in [("tables.bin", tables()), ("dictionary.bin", source("dictionary.bin"))]:
        if "--write" in sys.argv:
            (OUT / name).write_bytes(data)
        if (OUT / name).read_bytes() != data:
            raise ValueError(name)
