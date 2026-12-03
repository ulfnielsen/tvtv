# Quick Look Parquet Labels Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Show embedded Parquet column labels under the corresponding names in Finder’s Quick Look.

**Architecture:** `FilePreview` owns metadata extraction, and the extension passes optional labels to the existing AppKit header by source column index. No second renderer or label reader.

**Tech Stack:** Swift, AppKit, DuckDB, existing Rust Parquet footer reader.

**Spec:** [Parquet column labels in Quick Look](../specs/2026-12-02-quick-look-parquet-labels-design.md)

## Global Constraints

- Leave unlabeled files, column names, the preview row limit, other formats, and the app unchanged.
- No changes to signing, sandboxing, or file associations.

## Review Focus

- A mix of labeled and unlabeled columns, including Unicode, preserves exact label-to-column mapping.
- Absent or malformed Arrow metadata still allows normal preview of rows.
- Quick Look passes labels to the correct header positions and keeps the normal header height for unlabeled files.

### Task 1: Carry Parquet labels through to the shared header

**Files:** `Packages/TVTVCore/Sources/TVTVCore/FilePreview.swift` (metadata), `TVTVQuickLook/PreviewViewController.swift` (header wiring), `TVTVAppTests/DataSourceTests.swift` (real reader), `scripts/tests/quick-look-preview.sh` and `scripts/tests/quick-look-preview/{main,TVTVCore}.swift` (header smoke test).

**Interface:** `FilePreview.Column.label: String?`, with `init(name:type:label:)` defaulting `label` to `nil`.

- [x] Add `testFilePreviewReadsEmbeddedParquetColumnLabels` using `data/fixtures/derive-parquet-column-labels.parquet`, asserting names `["USUBJID", "AGE", "SEX", "XAGE"]` and labels `["Unique Subject Identifier", "Age", nil, "Âge à la visite"]`. Extend the malformed-metadata fixture and capped unlabeled preview tests to assert nil labels and unchanged rows.
- [x] In the smoke harness, add the optional label to the fixture reader and test a mixed labeled/unlabeled Parquet result. Compile the harness module with `-enable-testing` and use `@testable import TVTVCore` to check `columnLabel(atDisplayIndex:)`. Assert a 38-point labeled header and the existing 28-point unlabeled header.
- [x] Run `bash scripts/tests/quick-look-preview.sh` and the `DataSourceTests` command below. Expect the header test to fail because the controller drops the labels and the reader test build to fail because `FilePreview.Column.label` is missing.
- [x] Add the optional column label. In `FilePreview.load`, read labels from `ParquetColumnLabels.read(from:)` only for `.parquet` and attach them using the schema column names. In `PreviewViewController.previewView`, build `[Int: String]` from the enumerated preview columns and pass it as `columnLabels` to the shared header.
- [x] Rerun both test commands. Expect all tests to pass. Check `git diff --check` and review the README’s Quick Look description for a targeted update. Do not replace the installed app or publish a release.

```sh
bash scripts/tests/quick-look-preview.sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild test \
  -project TVTV.xcodeproj -scheme TVTVApp -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath build/xcode \
  -only-testing:TVTVAppTests/DataSourceTests
```
