#!/usr/bin/env bash
# Run the gates that need the sibling repositories and stock DD servers.
# GOOSE_OPT selects the profile. See SPEC.md for the environment.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${GOOSE_OPT:?set -O0 or -O2}"
export GOOSEW_DAEMON=0
linux=${GOOSE_LINUX:?goose-linux checkout required}
cpus=$(python3 -c 'import os; print(",".join(map(str, sorted(os.sched_getaffinity(0))[:2])))')

run() {
    echo "::group::$*"
    python3 "$@"
    echo "::endgroup::"
}
pair() {
    echo "::group::two CPUs: $*"
    taskset -c "$cpus" python3 "$@"
    echo "::endgroup::"
}

case "${1:-}" in
    linux)
        https=${GOOSE_HTTPS:?goose-https checkout required}
        control=${GOOSE_STOCK_DD:?control stock DD required}
        run integration/test_transport.py --required "$linux"
        run integration/test_guest_stream.py --required "$linux"
        run integration/test_native_stream.py "$linux"
        run integration/test_native_stream.py --routed "$linux"
        run integration/test_owner.py "$linux"
        run integration/test_churn.py "$linux"
        pair integration/bench_workers.py "$linux"
        pair integration/bench_transport.py "$linux" --oracle "$control"
        pair integration/bench_guest_stream.py "$linux" --oracle "$control"
        pair integration/bench_mixed.py "$linux" --oracle "$control"
        records=$(mktemp -d)/records
        run integration/https_producer.py "$linux" "$records"
        profile=release
        if [[ "$GOOSE_OPT" == -O0 ]]; then profile=fast; fi
        run integration/https_wire.py "$https" "$records" "$profile"
        # C15 builds both HTTPS profiles itself, so one run covers them.
        if [[ "$GOOSE_OPT" == -O2 ]]; then run integration/test_https.py "$https"; fi
        ;;
    restored)
        set -- "$linux" "${GOOSE_SQLITE:?goose-sqlite checkout required}" "${GOOSE_STOCK_DD:?control stock DD required}"
        run integration/test_restored.py "$@"
        run integration/test_native_restored.py "$@"
        run integration/test_live_generation.py "$@"
        run integration/test_control_stream.py "$@"
        run integration/test_control_stream.py --core "$@"
        pair integration/bench_native_restored.py "$@"
        pair integration/profile_restored.py "$@"
        pair integration/bench_guest_stream.py "$linux" --restored "$2" --oracle "$3"
        pair integration/bench_gzip.py "$@"
        ;;
    gzip)
        set -- "$linux" "${GOOSE_SQLITE:?goose-sqlite checkout required}" "${GOOSE_STOCK_DD:?control stock DD required}" \
            --native-stock "${GOOSE_NATIVE_DD:?native stock DD required}"
        run tests/profile_gzip.py --before-slide
        run integration/bench_gzip.py "$@" --compare --series
        run integration/bench_gzip.py "$@" --before-slide --series
        run integration/bench_gzip.py "$@" --before-slide --series --split
        pair integration/bench_gzip.py "$@" --before-slide --series --queue
        pair integration/test_native_stream.py --single "$linux"
        pair integration/bench_gzip.py "$@" --single --series
        pair integration/bench_gzip.py "$@" --single --series --queue
        ;;
    *) echo "usage: integration/paired.sh linux|restored|gzip" >&2; exit 2 ;;
esac
