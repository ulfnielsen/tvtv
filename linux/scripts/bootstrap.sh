#!/usr/bin/env bash
# Prepare the Linux build: fetch + patch duckdb-swift, generate the adapted
# tests. Idempotent; safe to re-run.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LINUX="$ROOT/linux"
DEPS="$LINUX/.build-deps"
DUCKDB="$DEPS/duckdb-swift-linux"
DUCKDB_TAG="v1.1.3"   # must match the exactVersion in project.yml / Package.swift

echo "==> duckdb-swift $DUCKDB_TAG"
if [ ! -d "$DUCKDB" ]; then
    mkdir -p "$DEPS"
    git clone --depth 1 --branch "$DUCKDB_TAG" \
        https://github.com/duckdb/duckdb-swift.git "$DUCKDB"
    rm -rf "$DUCKDB/.git"
else
    echo "    already present, skipping clone"
fi

# The patch is not idempotent, so only apply it if it has not been applied yet.
if [ -f "$DUCKDB/Sources/DuckDB/Extensions/Column+TabularData.swift" ]; then
    echo "==> applying patches/duckdb-swift-linux.patch"
    #   1. Column+TabularData.swift imports TabularData, which is Apple-only.
    #      TVTV never uses DataFrame, so the file is deleted outright.
    #   2. Decimal+IntHuge.swift / CTypeUtilities.swift read Decimal's
    #      _mantissa / _length / _exponent. Those are public on Apple's
    #      Foundation but `internal` in swift-foundation, so the conversions are
    #      reimplemented via description / arithmetic instead.
    patch -d "$DUCKDB" -p1 --forward < "$LINUX/patches/duckdb-swift-linux.patch"
else
    echo "    already patched, skipping"
fi

# These headers must include their fixed-width integer declarations directly. Recent
# Linux C++ headers no longer expose them through the unrelated includes.
if ! grep -Fxq '#include <stdint.h>' "$DUCKDB/Sources/Cduckdb/duckdb/third_party/thrift/thrift/Thrift.h"; then
    patch -d "$DUCKDB" -p1 --forward < "$LINUX/patches/duckdb-thrift-stdint.patch"
fi
if ! grep -Fxq '#include <stdint.h>' "$DUCKDB/Sources/Cduckdb/duckdb/third_party/fsst/libfsst.hpp"; then
    patch -d "$DUCKDB" -p1 --forward < "$LINUX/patches/duckdb-fsst-stdint.patch"
fi

# This Swift package has no library evolution. Implementation-only C imports
# can produce inconsistent type layouts when optimized callers read results.
while IFS= read -r -d '' source; do
    if grep -Fxq '@_implementationOnly import Cduckdb' "$source"; then
        sed -i 's/^@_implementationOnly import Cduckdb$/import Cduckdb/' "$source"
    fi
done < <(find "$DUCKDB/Sources/DuckDB" -name '*.swift' -type f -print0)

echo "==> tvtv-vortex (Rust staticlib)"
if command -v cargo >/dev/null 2>&1; then
    # Vortex support: VortexReader links libtvtv_vortex.a. The Linux targets use
    # --whole-archive, the ELF counterpart of project.yml's Mach-O -force_load.
    ( cd "$ROOT/rust/tvtv-vortex" && cargo build --release --lib )
else
    echo "    cargo not found -- .vtx support will fail to link" >&2
fi

echo "==> generating adapted tests"
python3 "$LINUX/scripts/adapt-tests.py"

echo
echo "Bootstrap complete. Next:"
echo "    cd linux && swift test                       # shared core tests"
echo "    cd linux && swift build -c release          # builds tvtv-gtk and tvtv-linux"
