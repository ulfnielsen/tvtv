# Shared App Grid in Quick Look Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the Finder test branch’s separate table with TVTV’s existing optimized grid.

**Architecture:** Both hosts use `GridTableView`, `GridTableHeaderView`, `GridContainerView` and `ColumnLayout`. The app injects its existing `RowStore`; Quick Look injects an immutable loaded prefix and owns only the footer, request handling, and error presentation.

**Tech Stack:** Swift, AppKit, Xcode, macOS 14+.

**Spec:** [Share TVTV’s grid with Quick Look](../specs/2026-12-02-shared-quick-look-grid-design.md).

## Global Constraints

- Preserve app paging, search, editing, sort/filter and current appearance. No second renderer or new table view class.
- Quick Look retains the 200-row cap, displayed total, error view, stale-result protection and sandbox. No WebKit/network entitlement or Dataset-JSON changes.
- Do not push, release or replace the installed app.

## Review Focus

- Horizontal header alignment must be tested against the actual shared AppKit grid, not a test table substitute.
- Empty preview keeps its schema; wide previews render and scroll with bounded loaded cells.
- Read-only header hides and ignores app-only controls. Preview omits the minimap; app retains both.
- A late completion cannot replace a newer preview, and error rendering clears the grid.

### Task 1: Plug the existing grid into Finder

- [x] Change the controller smoke host to check that the preview uses `GridTableView` and `GridTableHeaderView`, only 200 rows are selectable from a 250-row source, header position is vertically fixed and follows the clip horizontally, and header gestures do not change the preview. Link real shared drawing files and stub only reader I/O. Run `bash scripts/tests/quick-look-preview.sh` and observe RED.
- [x] Put `Cell` and public `GridRowSource` in a small core file. Require `columns`, `totalRowCount`, `row(at:)`, `rows(at:)`, and the existing `onPageLoaded` contract. Keep `RowStore` conforming, and let `GridTableView.init(rowStore:columnLayout:)` consume the interface. Move `GridContainerView` into a separate AppKit-only source file so both hosts use it without requiring SwiftUI state in the preview harness.
- [x] Add default-on `allowsColumnInteraction` to `GridTableHeaderView` and `showsMinimap` to `GridTableView`; turn both off in Quick Look. Use the same label/type drawing. Replace the extension’s separate renderer with the shared views and a private source for `FilePreview.rows`.
- [x] Rerun smoke tests and core suite; build and verify the native embedded extension. Test Finder on a wide fixture when the registered test build can be used. Review and commit code on the native branch, without publication.

Verification: the AppKit harness passed after failing for the separate table and for the preview minimap. TVTVCore ran 270 tests (one opt-in corpus skip), with zero failures. The Release build passed; the extension remains sandboxed with no WebKit linkage or network-client entitlement. Finder loaded the worktree extension and showed 200 of 250 Parquet rows; both scroll axes moved.
