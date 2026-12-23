#!/usr/bin/env bash
# Rebuild one digest-pinned stock DD reference server. Run as root inside a
# disposable buildpack-deps:trixie container, because this removes the shared
# SQLite link from the system. Both digests require static SQLite.
set -euo pipefail
usage="usage: integration/build_stock.sh control|native WORKDIR OUTPUT"
[[ $# == 3 ]] || { echo "$usage" >&2; exit 2; }
case "$1" in
    control) guest=0 want=38ab9ebcaff9c8696d4026b0a59167ed4518f2dcd498faa689808e5cb3a86179 ;;
    native) guest=1 want=66bd5d60e745894054f29821fa8703803c3e8af39f1d7f07f248a19c0edfb619 ;;
    *) echo "$usage" >&2; exit 2 ;;
esac
[[ $(. /etc/os-release && echo "$ID $VERSION_ID") == "debian 13" ]] || { echo "Debian 13 required" >&2; exit 1; }
work=$(mkdir -p "$2" && realpath "$2")
output=$(realpath -m "$3")

fetch() {
    curl -fsSL --retry 3 "$1" -o "$work/$2.tar.gz"
    echo "$3  $work/$2.tar.gz" | sha256sum --check
    tar -xzf "$work/$2.tar.gz" -C "$work"
}

dd=ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae
pkg=goose-to-wasm-v2026.6-2-linux-x64
fetch "https://codeload.github.com/mewhhaha/dd/tar.gz/$dd" "dd-$dd" \
    abc1b96ae7ce0fb84e089784c224b0df8a245bd7c0c85ed899104c989a560f67
fetch "https://github.com/mewhhaha/goose-to-wasm/releases/download/v2026.6-2/$pkg.tar.gz" "$pkg" \
    657e8b1a0c5cda9d3ee6511df7162bd46efd991dbfda9a17d563f0ebea4c1228

rm -f /usr/lib/x86_64-linux-gnu/libsqlite3.so
cd "$work/dd-$dd"
env -u WTIME_AOT GOOSEW_DAEMON=0 GOOSEW="$work/$pkg/bin/goosew" \
    DD_BUILD_NATIVE_GUEST=$guest CC=gcc DD_FAST=0 ./build.sh server
echo "$want  out/dd_server" | sha256sum --check
install -D -m 755 out/dd_server "$output"
