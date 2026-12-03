#!/usr/bin/env bash
# Exercise the production Quick Look controller and shared AppKit renderer
# with deterministic file-reader fixtures. No app installation is needed.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fixtures="$repo/scripts/tests/quick-look-preview"
build="$(mktemp -d "${TMPDIR:-/tmp}/tvtv-quick-look-test.XXXXXX")"
trap 'rm -rf "$build"' EXIT

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
swift=(xcrun --sdk macosx swiftc -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$build/ModuleCache")
core="$repo/Packages/TVTVCore/Sources/TVTVCore"
"${swift[@]}" -module-name TVTVCore -enable-testing -parse-as-library -whole-module-optimization -emit-module \
    -emit-module-path "$build/TVTVCore.swiftmodule" -emit-object \
    "$core/"{GridRowSource,GridTableView,GridTableHeaderView,GridContainerView,ColumnLayout,GridGeometry,RowClipboard,RowContentView,GrayRowView,MinimapOverlayView}.swift \
    "$fixtures/TVTVCore.swift" -o "$build/TVTVCore.o"
"${swift[@]}" -I "$build" "$build/TVTVCore.o" \
    "$repo/TVTVQuickLook/PreviewViewController.swift" "$fixtures/main.swift" \
    -o "$build/check-preview"
"$build/check-preview"
