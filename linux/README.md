# TVTV on Linux

TVTV for Linux includes the GTK4 desktop app (`tvtv-gtk`) and a command-line
viewer (`tvtv-linux`). Both use the same DuckDB paging, file reader, and
Parquet column-label support as TVTV v1.1.1 on macOS. Both open Parquet, CSV,
TSV, DuckDB, Vortex, and CDISC Dataset-JSON (`.json` and `.ndjson`).

## Quick start

```sh
linux/scripts/bootstrap.sh          # fetch + patch duckdb-swift, generate tests
cd linux
swift test                          # shared core tests
swift build -c release              # builds tvtv-gtk and tvtv-linux
```

Use `tvtv-linux` to inspect a file or run a SQL query from the terminal.

```sh
tvtv-linux <file> [--rows N] [--sql "SELECT ..."]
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

## Build and test compatibility

**1. duckdb-swift builds DuckDB from C++ source.** Its Swift wrapper needs
two adaptations on Linux.
`Column+TabularData.swift` imports the Apple-only `TabularData` (deleted — TVTV
never uses `DataFrame`), *and* `Decimal+IntHuge.swift` / `CTypeUtilities.swift`
read `Decimal`'s `_mantissa` / `_length` / `_exponent`, which are public on
Apple's Foundation but `internal` in swift-foundation. Those conversions are
reimplemented via `description`/arithmetic. See
`patches/duckdb-swift-linux.patch`. Recent C++ toolchains also need the
bundled Thrift and FSST headers to include `<stdint.h>` directly.
The bootstrap also replaces the wrapper's implementation-only C imports so
optimized builds can read DuckDB result sets reliably.

**2. Linux XCTest cannot discover `@MainActor` test methods.** It casts to
`(Self) -> () throws -> ()`; an isolated method is a different type, and the run
aborts with SIGABRT. `scripts/adapt-tests.py` moves isolation from each test class to its
method body via `MainActor.assumeIsolated`. The macOS tests stay the single
source of truth; `linux/Tests/` is generated and gitignored.

## The GTK4 grid (`tvtv-gtk`)

The view-layer risk is **retired**. `tvtv-gtk` is a working GTK4 window that
custom-draws the grid via Cairo/Pango over the real `RowStore`.

Two findings changed the plan for the better:

**No Swift GTK binding is needed.** A custom-drawn grid touches almost none of
GTK's widget surface, so `Sources/CGtk` is a `systemLibrary` module map over
`gtk/gtk.h` and Swift calls the C API directly. That removes the
`rhx/SwiftGtk` dependency — previously the single largest risk in this port —
along with its gobject-introspection build step. Only `libgtk-4-dev` is
required; the introspection tooling is not.

**Do not size the widget to the content.** At 100M rows a full-height widget
would be 2e9 px tall and Cairo's coordinate space is 24.8 fixed point (~8.4M
px). Instead the `GtkDrawingArea` stays viewport-sized and an explicit
`GtkAdjustment` carries a **row index** rather than a pixel offset — the same
trick `NSTableView` uses internally. Verified at 100,000,000 rows:

```
$ tvtv-gtk --headless
rows: 100000000  columns: id, label, note, score
drew 25 rows this frame (max 25) at firstRow=70762694
```

25 rows drawn while sitting 70 million rows deep: work per frame is constant in
the row count.

```sh
tvtv-gtk                          # no file: opens a file chooser
tvtv-gtk --demo                   # 100M synthetic rows (paging fixture)
tvtv-gtk <file>                   # open a file
tvtv-gtk <file> --sort 3:desc     # apply a sort at startup
tvtv-gtk <file> --search note_42  # seed the search box
tvtv-gtk <file> --exclude 'note:note_1,(null)'   # apply a quick filter
tvtv-gtk <file> --move 3:0        # reorder a column
tvtv-gtk <file> --edit 5:1=new --undo --save-to out.parquet   # edit path
tvtv-gtk <file> --sql "SELECT ..."   # run a query at startup
tvtv-gtk <file> --attach other.csv   # register another file as a view
tvtv-gtk <file> --export-csv out.csv # write the current view out
tvtv-gtk <file> --complete "SELECT no"   # show SQL completions for a caret
tvtv-gtk <file> --snapshot o.png  # render offscreen to PNG and exit
tvtv-gtk <file> --headless        # scripted scroll/sort/search check, then exit
```

`--snapshot` renders through the same draw routine into a Cairo image surface,
so UI can be verified without grabbing the window off the screen (where other
windows occlude it).

**It is driven by the real `DataGridCoordinator`.** Sorting, column geometry and
paging are not reimplemented — clicking a header calls `toggleSort`, which
rebuilds the store through the same tested path the macOS app uses, and column
hit-testing/resize goes through `ColumnLayout`. This file is event plumbing plus
a Cairo/Pango draw routine.

Click a row to select it, Shift-click to extend the selection, and Ctrl-click
to toggle a row. Arrow keys move the selection, and Page Up / Page Down move a
full page while keeping the selected row at the same vertical position when
space allows. The footer shows the current row, the visible row count under
the active filter, and the selection count. Ctrl+Alt+G jumps to a 1-based row.
Ctrl+C copies selected rows as TSV and Ctrl+Alt+C includes column headers.

Click a header to sort, drag an edge to resize, or drag the header to reorder
columns. The quick filter offers Select All and Select None and distinguishes
SQL NULL from a literal `(null)` value. Use the column picker to scope search
to one column. Return and Shift+Return step through matches in loaded rows.

The SQL box supports autocomplete and accepts the first suggestion with Tab.
The file is available as `data` and by its filename alias, and Attach adds
Parquet, CSV, TSV, or Dataset-JSON views for joins. Failed opens and queries
keep the previous view available.

Use Ctrl+S to save edits or Ctrl+Shift+S to save a copy of the open file,
edited table, or query result. Dataset-JSON documents can be saved as JSON or
NDJSON with their original column metadata. Ctrl+W closes the window.

A scrollbar with nothing to scroll is **hidden**, not left inert — so with no
horizontal bar the vertical one runs the full height.

### Matching the AppKit grid

The drawing follows `GridTableHeaderView` / `RowContentView` rather than
approximating them:

- **Row pitch 22** — `rowHeight` 20 plus `intercellSpacingHeight` 2, as the
  `NSTableView` is configured. Content paints in the top 20.
- **Header gutter** — each column reserves `leadingGutterWidth` (28pt) for a
  sort glyph then a filter glyph, with the label starting at `labelTextX`.
  The sort glyph is a neutral "≡" until that column is the sort column, then a
  filled accent triangle; the filter glyph is a funnel, filled when the column
  has exclusions. Those helpers now live in the Linux shim, copied verbatim.
- **Labels are `name TYPE`** — the name bold in the label colour so it is what
  you scan for, the type smaller and secondary. The type is dropped entirely
  when it will not fit whole, rather than truncated to `VAR…`.
- **Hovering a column edge shows the resize cursor**, so the 5pt drag zone
  (`GridTableHeaderView.resizeHitZone`) is discoverable at all.
- **A `.null` cell draws blank**, not a "NULL" literal — `RowContentView`'s
  documented choice. (The `tvtv-linux` CLI still prints NULL, where a blank
  would be ambiguous against an empty string.)
- **Grid line** at `cellRight - 0.5`, 0.5pt.
- **Text ellipsizes** at the end rather than clipping, matching AppKit's
  `.truncatesLastVisibleLine`.
- A primary click on the **filter glyph zone** opens the quick filter; a
  secondary click anywhere in the header still does too.
Highlighting mirrors `RowContentView`: the focused match wins over other
matches in the row.

A header press becomes a **sort** on release, or a **reorder** if it travels
past `GridTableHeaderView.dragThreshold` first — so a sloppy click still sorts.
The minimap's geometry is `MinimapOverlayView.indicatorFrame`, copied verbatim
into the shim and covered by the ported tests.

Dataset-JSON labels and embedded Parquet column labels appear on a second
line below the column names.

Like the macOS grid, search scans **loaded rows only** — never a SQL scan — so
the count is "N matches in what has been paged in".

### Editing

Edit mode materializes the source into a DuckDB table with an internal row
key. Edits and undo follow that key through sorting and filtering. Save and
export omit the internal key. Ctrl+S writes back to the current file, and
Save As writes a separate copy.

A value that will not cast to the column's type is rejected and leaves the cell
unchanged — `applyEdit` returns false and the dirty flag stays put.

### Screenshotting on Wayland (tooling note — not a run requirement)

**Run `tvtv-gtk` with no environment overrides.** GTK picks its backend at
runtime and uses Wayland natively on a Wayland session, which is what you want.

The caveat is only about *capturing* the window. A Wayland surface is invisible
to X11 tools, so `xwininfo` / `xwd` report no window even while the app is
running perfectly — verified:

| run | visible to `xwininfo` |
| --- | --- |
| `WAYLAND_DISPLAY` set (normal) | no — it is a Wayland surface |
| `env -u WAYLAND_DISPLAY GDK_BACKEND=x11` | yes — XWayland |

So a screen grab needs the app pushed onto XWayland first. Prefer `--snapshot`,
which renders through the same draw routine into a Cairo image surface with no
display server involved at all.

### Running GTK alongside Swift concurrency

`DataGridCoordinator` hops to the main actor with `Task { @MainActor in ... }`,
which on Linux enqueues onto **libdispatch's main queue**. `g_main_loop_run`
blocks the thread and never drains that queue, so `applyPageLoaded` —
and therefore `recomputeMatches` — never runs: pages load but nothing ever
surfaces. The fix is to invert ownership. libdispatch owns the thread and GTK
is pumped from a main-queue timer:

```swift
let gtkPump = DispatchSource.makeTimerSource(queue: .main)
gtkPump.schedule(deadline: .now(), repeating: .milliseconds(8))
gtkPump.setEventHandler { while g_main_context_iteration(nil, 0) != 0 {} }
gtkPump.resume()
dispatchMain()
```

Anything reusing this Swift core under GTK will hit the same wall.

The front end must also **request every page the viewport spans**, not just the
one holding the first row: `RowStore` pages at 10,000 rows, so a viewport
straddling a boundary otherwise renders the tail of the loaded page and then
blank. And it must call `GridTableView.onVisibleRowsChanged`, which is what
drives the coordinator's prefetch and its debounced visible-row publish —
without it, prefetch never runs and `visibleFirstRow`/`visibleLastRow` stay
stale.

Relatedly, the front end must **never** assign `RowStore.onPageLoaded` — the
coordinator owns it. `GridTableView.onReloadVisible` is the repaint hook, and it
must be re-attached after every sort/filter because the coordinator builds a new
`GridTableView` each time.

GTK needs *a* display server but not specifically X11 — this build links both
the Wayland and X11 backends (and broadway); pick with `GDK_BACKEND`. With no
display at all, `gtk_init` fails, so CI needs Xvfb or a compositor.

## Remaining work

- **Query errors are vague.** duckdb-swift reports most failures as
  `connectionQueryError(reason: nil)` with no detail, so the message echoes the
  offending SQL because that is the only useful context available.
- **Page loads are FIFO and never cancelled**, so the front end must not
  request them from the draw. Doing so queues a page for every position
  scrolled through, and the page you actually stop on ends up behind all of
  them — 20 quick jumps put the settled page 3 seconds away, and enough
  scrolling puts it tens of seconds away. `settleTick` requests only the range
  that has held still for ~150ms, which drops that to ~300ms and loads no
  wasted pages at all.
- **Deep paging cost.** `RowStore` applies LIMIT/OFFSET in an inner query so
  the `::VARCHAR` casts only run over the page's own rows; with the casts
  outside, DuckDB evaluated them for every skipped row too (measured 1.106s vs
  0.344s for a page at OFFSET 4,990,000 of a 10M-row parquet). What remains is
  DuckDB counting past the offset — roughly 400ms for a deep page, ~1.2s when
  the viewport straddles a page boundary and two pages load. Going faster than
  that needs a different access path (a row-number range over a materialised
  table) rather than OFFSET.
- **Sorting very large files is slow, and this is not Linux-specific.**
  `RowStore` pages with `SELECT … ORDER BY … LIMIT n OFFSET m`, so *every page
  request re-sorts the whole view*. On the 5M-row fixture the first sorted page
  costs ~700 ms (release); a 100M-row synthetic sort did not finish inside a
  9-minute budget in a **debug** build, which is where I stopped digging. The
  macOS app pages the same way, so it is worth measuring there too. There is
  also no progress affordance — a sort just looks stuck.
- **Vortex is wired up.** `rust/tvtv-vortex` builds unmodified; the Linux
  targets link `libtvtv_vortex.a` with `--whole-archive`, the ELF counterpart of
  `project.yml`'s Mach-O `-force_load`. `bootstrap.sh` builds it. Both FFI entry
  points are exercised: `convertToParquet` (`.vtx` is transcoded to a temp
  parquet and paged through DuckDB, as on macOS — the temp file is removed on
  exit) and `loadPreview` (`tvtv-linux --vortex-preview`).

  Generate a fixture with the crate's own example:

  ```sh
  cd rust/tvtv-vortex
  cargo run --release --offline --example parquet_to_vtx -- in.parquet out.vtx
  ```
- **Quick Look.** Finder preview integration is specific to macOS.
- **Packaging.** The xcodegen / codesign / notarize pipeline is macOS-only.
