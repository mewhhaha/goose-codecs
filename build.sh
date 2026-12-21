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

pkg=goose-to-wasm-v2026.6-13-linux-x64
if [[ -n "${GOOSEW:-}" ]]; then
    goosew_bin="$GOOSEW"
elif [[ -x "$HOME/.local/opt/$pkg/bin/goosew" ]]; then
    goosew_bin="$HOME/.local/opt/$pkg/bin/goosew"
else
    unpack "https://github.com/mewhhaha/goose-to-wasm/releases/download/v2026.6-13/$pkg.tar.gz" \
        45a83e203fb17405bcb92fba7d3a70066d9185286fd5cd20a0077dd0d89ac7b2
    goosew_bin="$stage/$pkg/bin/goosew"
fi
if [[ -n "${WTIME_AOT:-}" ]]; then
    wtime_bin="$WTIME_AOT"
elif [[ -x "$HOME/.local/opt/wtime-v0.18.27/wtime-aot" ]]; then
    wtime_bin="$HOME/.local/opt/wtime-v0.18.27/wtime-aot"
else
    unpack "https://github.com/mewhhaha/wtime/releases/download/v0.18.27/wtime-aot-v0.18.27-x86_64-unknown-linux-gnu.tar.gz" \
        6337a7ea40b8da4477c5f42514715c0cfaba51b3f3486d19f4056c9f7c74bf9b
    wtime_bin="$stage/wtime-aot"
fi

if [[ $# == 0 ]]; then set -- encode; fi
for target in "$@"; do
    case "$target" in
        encode|frames|decode) source="src/$target.goose" ;;
        /*.goose) source="$target"; target=${source##*/}; target=${target%.goose} ;;
        *) echo "expected encode, frames, decode or absolute .goose path" >&2; exit 2 ;;
    esac
    "$goosew_bin" "$source" --target wasm-direct \
        --wasm-bundled-host --wasm-memory64 --wasm-max-pages 65536 "$opt" -o "build/$target.wasm"
    "$wtime_bin" "build/$target.wasm" --backend x64 --guard-pages -o "build/$target.elf"
done
