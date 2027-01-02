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

pkg=goose-to-wasm-v2026.6-40-linux-x64
if [[ -n "${GOOSEW:-}" ]]; then
    goosew_bin="$GOOSEW"
elif [[ -x "$HOME/.local/opt/$pkg/bin/goosew" ]]; then
    goosew_bin="$HOME/.local/opt/$pkg/bin/goosew"
else
    unpack "https://github.com/mewhhaha/goose-to-wasm/releases/download/v2026.6-40/$pkg.tar.gz" \
        a403f6e2a02e4fdeb5cc3b96187b6ff8bf26b0457ecd24e3dfb529a75a01b5d0
    goosew_bin="$stage/$pkg/bin/goosew"
fi
wtime_bin_sha=01cd465f896350a71a0c5c5b2fa2ee850a28995f9fbd3bcea050f37c84e1b941
if [[ -n "${WTIME_AOT:-}" ]]; then
    wtime_bin="$WTIME_AOT"
elif [[ -x "$HOME/.local/opt/wtime-v0.18.64/wtime-aot" ]] && echo "$wtime_bin_sha  $HOME/.local/opt/wtime-v0.18.64/wtime-aot" | sha256sum --check --status; then
    wtime_bin="$HOME/.local/opt/wtime-v0.18.64/wtime-aot"
else
    unpack "https://github.com/mewhhaha/wtime/releases/download/v0.18.64/wtime-aot-v0.18.64-x86_64-unknown-linux-gnu.tar.gz" \
        f6e4558d54bc3c5685dcefefd57b246b3f464a2d158b866e3129b80c4e23aa08
    wtime_bin="$stage/wtime-aot"
    echo "$wtime_bin_sha  $wtime_bin" | sha256sum --check --status
fi

# wtime-aot accelerates the one-byte CRC-32 loop only in -O2 output. Build -O0
# from a tree of links whose codecs use the sliced tables. Sets $source.
use_sliced_crc() {
    local dir=${source%/*} tree support entry
    support="$dir/codecs/support.goose"
    if [[ ! -f "$support" ]] || ! grep -q '^const CRC_FOLD: bool = true;$' "$support"; then return; fi
    dir=$(cd "$dir" && pwd)
    tree=$(mktemp -d "$stage/source.XXXXXXXX")
    mkdir "$tree/codecs"
    for entry in "$dir"/* "$dir"/codecs/*; do
        case "$entry" in
            "$dir/codecs"|"$dir/codecs/support.goose") ;;
            *) ln -s "$entry" "$tree/${entry#"$dir"/}" ;;
        esac
    done
    sed 's/^const CRC_FOLD: bool = true;$/const CRC_FOLD: bool = false;/' \
        "$dir/codecs/support.goose" >"$tree/codecs/support.goose"
    source="$tree/${source##*/}"
}

if [[ $# == 0 ]]; then set -- encode; fi
for target in "$@"; do
    case "$target" in
        encode|frames|decode) source="src/$target.goose" ;;
        /*.goose) source="$target"; target=${source##*/}; target=${target%.goose} ;;
        *) echo "expected encode, frames, decode or absolute .goose path" >&2; exit 2 ;;
    esac
    if [[ "$opt" == -O0 ]]; then use_sliced_crc; fi
    # Without fixed regions this page budget gives every data stack its own
    # memory, which runs about twice as slow.
    "$goosew_bin" "$source" --target wasm-direct \
        --wasm-bundled-host --wasm-memory64 --wasm-fixed-regions --wasm-max-pages 262144 "$opt" -o "build/$target.wasm"
    "$wtime_bin" "build/$target.wasm" --backend x64 --guard-pages -o "build/$target.elf"
done
