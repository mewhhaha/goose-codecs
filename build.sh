#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ $(uname -sm) != "Linux x86_64" ]]; then
    echo "The pinned build tools require Linux x86-64" >&2
    exit 1
fi

opt=${GOOSE_OPT:--O2}
case "$opt" in -O0|-O2) ;; *) echo "GOOSE_OPT must be -O0 or -O2" >&2; exit 2 ;; esac
mkdir -p build
stage=$(mktemp -d build/tools.XXXXXXXX)
trap 'rm -rf -- "$stage"' EXIT

unpack() {
    local url="$1" sha="$2" archive="build/${2}.tar.gz"
    if [[ ! -f "$archive" ]]; then
        curl -fsSL --retry 3 "$url" -o "$stage/download"
        echo "$sha  $stage/download" | sha256sum --check --status
        mv "$stage/download" "$archive"
    fi
    echo "$sha  $archive" | sha256sum --check
    tar -xzf "$archive" -C "$stage"
}

pkg=goose-to-wasm-v2026.6-2-linux-x64
unpack "https://github.com/mewhhaha/goose-to-wasm/releases/download/v2026.6-2/$pkg.tar.gz" \
    657e8b1a0c5cda9d3ee6511df7162bd46efd991dbfda9a17d563f0ebea4c1228
unpack "https://github.com/mewhhaha/wtime/releases/download/v0.14.0/wtime-aot-v0.14.0-x86_64-unknown-linux-gnu.tar.gz" \
    a644f9a08e5052436e789c1bdd5c9bfed0be24699f2f9012e5482bda67516e44

if [[ $# == 0 ]]; then set -- encode; fi
for target in "$@"; do
    case "$target" in
        encode|frames|decode) source="src/$target.goose" ;;
        /*.goose) source="$target"; target=${source##*/}; target=${target%.goose} ;;
        *) echo "expected encode, frames, decode or absolute .goose path" >&2; exit 2 ;;
    esac
    "$stage/$pkg/bin/goosew" "$source" --target wasm-direct \
        --wasm-bundled-host --wasm-memory64 --wasm-max-pages 65536 "$opt" -o "build/$target.wasm"
    "$stage/wtime-aot" "build/$target.wasm" --backend x64 -o "build/$target.elf"
done
