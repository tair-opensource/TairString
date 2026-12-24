#!/usr/bin/env bash
# Build tairstring_module and run its TCL suites inside a Redis source tree's test
# framework. CI runs every job through this script, so a local run and a CI job
# execute the same steps.
#
# The Redis tree is cloned and built once per ref under .deps/ and reused.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEPS="$ROOT/.deps"

SERVER_REPO="https://github.com/redis/redis"
SERVER_REF="7.2"
SERVER_SRC=""
CLIENTS=4
JOBS=""
SUITES=()
RUNTEST_ARGS=()

usage() {
    cat <<'USAGE'
Usage: tests/run.sh [options] [-- extra runtest args]

  --server-ref REF     Redis git branch/tag (default: 7.2)
  --server-repo URL    Redis repository (default: https://github.com/redis/redis)
  --server-src DIR     Use an already-built Redis source tree instead of cloning
  --suite NAME         Run tests/NAME.tcl (repeatable; default: every tests/*.tcl)
  --clients N          Parallel test clients (default: 4)
  --jobs N             Parallel build jobs (default: CPU count, at most 8)
USAGE
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --server-ref) SERVER_REF="$2"; shift 2 ;;
        --server-repo) SERVER_REPO="$2"; shift 2 ;;
        --server-src) SERVER_SRC="$2"; shift 2 ;;
        --suite) SUITES+=("$2"); shift 2 ;;
        --clients) CLIENTS="$2"; shift 2 ;;
        --jobs) JOBS="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        --) shift; RUNTEST_ARGS=("$@"); break ;;
        *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

if [[ "$(uname -s)" == "Darwin" ]]; then
    CPUS="$(sysctl -n hw.ncpu)"
else
    CPUS="$(nproc)"
fi
JOBS="${JOBS:-$(( CPUS > 8 ? 8 : CPUS ))}"

build_server() {
    local src="$1"
    if [[ ! -d "$src/.git" ]]; then
        mkdir -p "$(dirname "$src")"
        git clone --quiet --depth 1 --branch "$SERVER_REF" "$SERVER_REPO" "$src"
    fi
    if [[ ! -x "$src/src/redis-server" ]]; then
        echo "==> building redis $SERVER_REF"
        make -C "$src" -j"$JOBS" MALLOC=jemalloc > "$src.build.log" 2>&1 || { tail -40 "$src.build.log" >&2; exit 1; }
    fi
}

if [[ -z "$SERVER_SRC" ]]; then
    SERVER_SRC="$DEPS/redis-$SERVER_REF"
    build_server "$SERVER_SRC"
fi

# The test framework puts each server's unix socket under <server>/tests/tmp, and
# socket paths are limited to ~104 bytes, so keep that directory on a short path.
# The link is recreated when /tmp was cleaned since the last run.
if [[ ! -L "$SERVER_SRC/tests/tmp" || ! -d "$SERVER_SRC/tests/tmp/" ]]; then
    rm -rf "$SERVER_SRC/tests/tmp"
    ln -s "$(mktemp -d /tmp/tairstring-tests.XXXXXX)" "$SERVER_SRC/tests/tmp"
fi

BUILD_DIR="$ROOT/build"
MODULE_DIR="$ROOT/lib"

echo "==> building module"
cmake -S "$ROOT" -B "$BUILD_DIR" > /dev/null
cmake --build "$BUILD_DIR" -j"$JOBS" > "$BUILD_DIR/build.log" 2>&1 || { tail -40 "$BUILD_DIR/build.log" >&2; exit 1; }

if [[ ${#SUITES[@]} -eq 0 ]]; then
    for f in "$ROOT"/tests/*.tcl; do
        SUITES+=("$(basename "$f" .tcl)")
    done
fi

# Older harnesses (Redis 5.0) do not know --dump-logs; where it exists it prints the
# server log of a failing test, which is the only trace a CI failure leaves.
HARNESS_ARGS=()
if grep -q -- '--dump-logs' "$SERVER_SRC/tests/test_helper.tcl"; then
    HARNESS_ARGS+=(--dump-logs)
fi

status=0
for suite in "${SUITES[@]}"; do
    sed -e "s#your_path#$MODULE_DIR#g" "$ROOT/tests/$suite.tcl" > "$SERVER_SRC/tests/unit/type/$suite.tcl"
    echo "==> running $suite against $(basename "$SERVER_SRC")"
    if ! (cd "$SERVER_SRC" && ./runtest --single "unit/type/$suite" --clients "$CLIENTS" "${HARNESS_ARGS[@]+"${HARNESS_ARGS[@]}"}" "${RUNTEST_ARGS[@]+"${RUNTEST_ARGS[@]}"}"); then
        status=1
    fi
done

exit $status
