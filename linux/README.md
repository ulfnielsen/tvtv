# TVTV on Linux

A feasibility spike, landed green: **the whole non-UI half of TVTV runs on
Linux**. `Packages/TVTVCore`'s logic — `RowStore` paging, sort, filter, search,
completion, column layout, `FilePreview`, and the 1,300-line
`DataGridCoordinator` — builds and passes its full test suite against DuckDB on
x86_64 Linux, unmodified apart from the `#if` guards noted below.

What is **not** here is the UI. The AppKit view layer has no Linux equivalent
and is the actual porting work; see *Remaining work*.

## Quick start

```sh
linux/scripts/bootstrap.sh          # fetch + patch duckdb-swift, generate tests
cd linux
swift test                          # 143 tests
swift build -c release              # builds tvtv-linux
```

`tvtv-linux` is a command-line front end over the ported core. It is **not**
the Linux GUI — it exists so the engine can be pointed at real files while the
GTK4 view layer is still being built.

```sh
tvtv-linux <file> [--rows N] [--sql "SELECT ..."]   # parquet / csv / tsv / duckdb
tvtv-linux --gen out.parquet --rows 200000          # write a fixture
tvtv-linux --bench --rows 5000000                   # synthetic paging benchmark
```

```
$ tvtv-linux data/bench/smoke.parquet --rows 4
smoke.parquet  —  200000 rows, 4 columns, 2.8 MB

  column  type
  ------  -------
  id      BIGINT
  label   VARCHAR
  note    VARCHAR
  score   DECIMAL

  id  label  note    score
  --  -----  ------  -----
  0   row_0  NULL    0.0
  1   row_1  note_1  1.5
  2   row_2  note_2  3.0
  3   row_3  note_3  4.5

  showing 4 of 200000 rows  (page loaded in 176.7 ms)
```

Rows come from the real `RowStore`, not a bespoke query — so this exercises the
same paging path the grid will use. `--sql` runs against the file as `data`;
statements that return no rows (`COPY`, `ATTACH`, `CREATE`) are executed
directly.

Requires a Swift 6 toolchain (developed against 6.3.3). If you do not have one:

```sh
curl -fsSL -O https://download.swift.org/swiftly/linux/swiftly-x86_64.tar.gz
tar -xzf swiftly-x86_64.tar.gz && ./swiftly init && swiftly install --use latest
```

`--bench` writes a 5M-row parquet file and drives it through the real
`RowStore`, as an end-to-end check that the engine works on this platform:

```
FilePreview: 5000000 rows   id:BIGINT, label:VARCHAR, note:VARCHAR, score:DECIMAL

cold read, first page     rows=5000000     21.5 ms   0 | row_0 | NULL | 0.0
random deep seek          rows=5000000    636.8 ms   3141592 | row_3141592 | note_592
jump to last row          rows=5000000   1013.8 ms   4999999 | row_4999999 | note_999
filtered (note IS NULL)   rows=714286      77.5 ms   0 | row_0 | NULL | 0.0
sorted DESC               rows=5000000    748.1 ms   4999999 | row_4999999 | note_999
```

Those are **cold** numbers: each line builds a fresh `RowStore` and does a full
scan with `OFFSET` and no page cache, so they are a worst case, not the
steady-state the grid actually sees. Build with `-c release` — a debug build
compiles DuckDB's C++ unoptimised and the deep seeks are ~35x slower.

## How this is wired

`linux/Sources/TVTVCore` is a **symlink** to `Packages/TVTVCore/Sources/TVTVCore`
— there is no second copy of the core to keep in sync. `linux/Package.swift`
excludes the AppKit files and builds in Swift 5 language mode, matching
`SWIFT_VERSION` in `project.yml`.

Two changes were made to the shared sources, both inert on macOS:

- `DataGridCoordinator.swift` — `import AppKit`/`SwiftUI`, the retained
  `NSPopover`, and `presentFilterPopover` are wrapped in `#if canImport(AppKit)`.
  The AppKit implementation is preserved verbatim; Linux gets a no-op stub so
  the call site is unchanged.
- `LinuxViewShim.swift` — new, entirely inside `#if !canImport(AppKit)`. Carries
  the exact API surface `DataGridCoordinator` consumes from the view layer, so
  the coordinator compiles and is exercised unchanged. The pure geometry
  functions (`GridTableView.drawWindow`, `minimapFraction`,
  `MinimapOverlayView.indicatorFrame`, `fractions`) are copied **verbatim** from
  the AppKit originals, so the tests exercise the real math.

## The two non-obvious blockers

**1. duckdb-swift needs two patches, not one.** It compiles DuckDB from C++
source with no Apple xcframework and no platform gate, but
`Column+TabularData.swift` imports the Apple-only `TabularData` (deleted — TVTV
never uses `DataFrame`), *and* `Decimal+IntHuge.swift` / `CTypeUtilities.swift`
read `Decimal`'s `_mantissa` / `_length` / `_exponent`, which are public on
Apple's Foundation but `internal` in swift-foundation. Those conversions are
reimplemented via `description`/arithmetic. See
`patches/duckdb-swift-linux.patch`.

**2. Linux XCTest cannot discover `@MainActor` test methods.** It casts to
`(Self) -> () throws -> ()`; an isolated method is a different type, and the run
aborts with SIGABRT. Since `DataGridCoordinator` is `@MainActor`, five test
classes are too. `scripts/adapt-tests.py` moves isolation from the class to each
method body via `MainActor.assumeIsolated`. The macOS tests stay the single
source of truth; `linux/Tests/` is generated and gitignored.

## Remaining work

- **The view layer (~2,000 LOC).** `GridTableView`, `GridTableHeaderView`,
  `RowContentView`, `MinimapOverlayView` custom-draw with `NSBezierPath` /
  `NSString`. The intended target is `GtkDrawingArea` + Cairo/Pango, which maps
  closely onto the existing "given a rect, draw cells" structure. **Unvalidated:**
  the `rhx/SwiftGtk` bindings track GTK 4.22 but are effectively
  single-maintainer. Spike a recycled 10k-row `GtkDrawingArea` before committing
  — that is the risk that could still sink this.
- **Vortex.** `rust/tvtv-vortex` builds clean on Linux (`cargo check` passes
  unmodified); only the Mach-O linker flags in `project.yml` (`-force_load`,
  `-undefined dynamic_lookup`) need ELF equivalents (`--whole-archive`).
  `VortexReader.swift` is excluded until that is wired up.
- **QuickLook** has no Linux analog; closest is a GNOME thumbnailer.
- **Packaging.** The xcodegen / codesign / notarize pipeline is macOS-only.
