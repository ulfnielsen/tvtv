# TVTV code review

- Date: 2026-12-02
- Base: `84e1c63` (`main`, one commit ahead of `origin/main` at `v1.0.9`)
- Scope: file open/attach, SQL results, editing and paging, Quick Look, and the documented release path. This is not an exhaustive line-by-line audit of the grid renderer or every input format.

## Executive summary

The Swift app, reusable grid package, and Rust decoding bridge have useful seams. The highest-risk defect is that editing a dataset with a real `rowid` column can update more than the selected row in a table that users can save over the original. Failed opens and SQL reruns can also leave the old grid on screen without its old backing view. The release script omits the core suite, depends on a checkout-local fixture through its app tests, and does not consistently undo a failed version stamp.

## Landscape and one end-to-end trace

- `TVTVApp` is the file/session and UI layer (6 Swift source files plus assets/config); `TVTVCore/Sources` contains 22 Swift and C bridge files. There are 23 core and 4 app test files. `TVTVQuickLook` has its own sandboxed target. The largest production files are `DataGridCoordinator.swift` (1,373 lines), `GridTableView.swift` (834), and `GridTableHeaderView.swift` (760).
- A Parquet URL enters `AppModel.open` (`TVTVApp/ContentView.swift:99`). `DataSource.open` uses the extension to choose DuckDB `read_parquet`, then probes the view with `LIMIT 0` for source names, indices and types (`TVTVApp/DataSource.swift:73–157,271–286`). Footer labels come through `ParquetColumnLabels` and the Rust Arrow schema reader, by physical name (`rust/tvtv-vortex/src/lib.rs:208–226`). The coordinator passes those columns into the header and gives the `RowStore` the view name and query spec. The store counts rows and pages `VARCHAR` projections; the grid maps source indices to display indices (`Packages/TVTVCore/Sources/TVTVCore/DataGridCoordinator.swift:606–676`, `RowStore.swift:99–116,163–212`). If editing is enabled, a materialized table takes the place of the read-only view. Quick Look independently creates a throwaway DuckDB catalog for the same input and renders a capped prefix as escaped HTML.
- The checked-in Derive fixture validates actual footer labels and leaves SQL names unchanged (`TVTVAppTests/DataSourceTests.swift:99–110`). Coordinator generation checks prevent obsolete *UI callbacks* from redrawing a newer view (`DataGridCoordinator.swift:683–689,1285–1292`); they do not make the underlying sequence of catalog changes atomic.

## Test and release preflight

- Reproduced destructive view replacement, the `rowid` collision, NULL filtering, and non-`main` DuckDB table lookup using the app's bundled DuckDB **v1.1.3** C object, not the newer Homebrew CLI.
- Reproduced a dirty stamp in an isolated temporary repo with mocked build preconditions and `xcodegen` returning 17. The release exited 1 with `project.yml` still at `1.1.0` / build `11`.
- The first baseline app test command timed out compiling DuckDB. The full retry exited 0; `xcresulttool` reports **60 passed, 0 failed, 0 skipped** on macOS 27.2.1, with linker warnings and the local ignored Vortex fixture present. Neither the core Swift suite nor the Rust suite was run as part of the review.
- GitHub CLI authentication, a local Developer ID Application identity, and an authenticated Apple notary profile were present. No `v1.1.0` tag was found locally or on `origin`. No build was uploaded, tagged, or published.

## Correctness findings

### P1 — A source column named `rowid` is treated as the edit key

`Packages/TVTVCore/Sources/TVTVCore/DataGridCoordinator.swift:504–517,575–586` and `RowStore.swift:163–173`:

```swift
"CREATE OR REPLACE TABLE \"\(Self.editView)\" AS SELECT * FROM \"\(source)\""
projection += ", rowid"
"UPDATE \"\(Self.editView)\" SET \"\(col)\" = \(setExpr) WHERE rowid = \(rowID)"
```

DuckDB binds `rowid` to the physical column if it exists. The pinned engine updated **both** rows of a two-row fixture whose visible `rowid` values were both 7. This is reachable when editing CSV or Parquet. Dataset-JSON parsing already rejects `rowid` (`TVTVAppTests/DatasetJSONTests.swift:589`); its writer and snapshot refresh still assume an unshadowed key and must keep working when the edit store changes. Use an explicit, collision-free internal key that is never shown or exported. Exercise duplicate, negative and nonnumeric source values, and confirm exports have only the original columns.

### P1 — Failed replacement breaks the view the grid still shows

`TVTVApp/ContentView.swift:99–129`, `TVTVApp/DataSource.swift:76–83,225–232`, and `Packages/TVTVCore/Sources/TVTVCore/DataGridCoordinator.swift:1040–1056`:

```swift
try? connection.execute("DROP VIEW IF EXISTS \"\(old)\"")
try connection.execute("DROP VIEW IF EXISTS \(quotedIdentifier(viewName))")
try connection.execute("DROP VIEW IF EXISTS \(Self.quoteIdentifier(Self.queryResultView))")
```

A failed open can remove the old `data` view, friendly alias, or attached catalog before reporting an error. Likewise a bad SQL rerun removes the previous `query_result`. In both paths the grid remains bound to the old name; cached rows can mask missing data until paging, filtering, or Save As. The SQL test at `Packages/TVTVCore/Tests/TVTVCoreTests/SQLEditorTests.swift:121–142` only fails the *first* query from a file view. Validate replacements before publishing state, with transactional DDL for multi-step opens; the pinned DuckDB build preserved the prior view on a failing `CREATE OR REPLACE`, and restored a detached catalog on rollback. Test the previous result's contents and SQL alias after a failed replacement, not just the coordinator's view flag.

### P2 — Quick filters hide SQL NULLs and confuse them with literal `(null)`

`Packages/TVTVCore/Sources/TVTVCore/DataGridCoordinator.swift:320,976–998` and `QuickFilterPopover.swift:111–115`:

```swift
public static let nullSentinel = "(null)"
case (let notIn?, false): return notIn
checkRow(label: "(null)", value: Self.nullRowValue)
```

`NOT IN` evaluates to UNKNOWN for NULL, so excluding only `hide` removes NULL rows too, even though their box remains checked. The same string backs the synthetic checkbox and any literal `(null)` from the data. Store NULL as its own filter value and preserve `IS NULL` for text-only exclusions. Test visible results with NULL, literal `(null)`, included text and excluded text together.

### P2 — DuckDB open/Quick Look discard the schema of the table they selected

`TVTVApp/DataSource.swift:239–268` and `Packages/TVTVCore/Sources/TVTVCore/FilePreview.swift:66–75`:

```swift
"SELECT table_name FROM information_schema.tables "
    + "WHERE table_catalog = … ORDER BY table_name LIMIT 1"
```

Both readers select only the table name and then query `catalog.table`. In the pinned engine, a valid database containing only `zoo.items` raised `Table with name items does not exist`; `catalog.zoo.items` returned the expected row. Neither query restricts the selection to base tables, despite promises to open the first table. Share one quoted, schema-qualified lookup with deterministic tie-breaking.

### P2 — Short pages can crash a cell lookup

`Packages/TVTVCore/Sources/TVTVCore/RowStore.swift:119–126`:

```swift
return stateQueue.sync { pages[page]?[local] }
```

Optional chaining handles an absent page, not an out-of-bounds index in a short or empty loaded page. The store fixes its count at init, but it fetches data later. If a file-backed view shrinks in between, the old count accepts a row that the loaded page doesn't contain. Guard the page-local bounds (as `rowID(at:)` already does), and test a table that shrinks between the count and fetch.

### P2 — Vortex is supported by the backend but omitted from File → Open

`TVTVApp/ContentView.swift:76,167–176` uses `openableExtensions = ["parquet", "csv", "tsv", "duckdb", "db", "json", "ndjson"]` to restrict the open panel. `TVTVApp/DataSource.swift:95` handles `"vtx", "vortex"`, and the app registers both extensions (`TVTVApp/Info.plist:39–40`). The same panel allowlist is also used by Attach even though Attach cannot handle `.duckdb` or `.db`. Tie the panels to their distinct backend capabilities; do not add formats the corresponding backend rejects.

## Release findings

### P1 — The documented test gate isn't reproducible from Git

`TVTVAppTests/DataSourceTests.swift:128–157` claims its fixture is checked in but loads `data/bench/clinical_like.vtx`; `.gitignore:4` excludes that path, and the benchmark generator does not produce the file. On a fresh checkout, both Vortex tests require a file unavailable from the repo. Use a deliberately synthetic fixture under `data/fixtures/` and clean up any Parquet generated by the tests. `scripts/release.sh:225–231` runs only `-scheme TVTVApp`, whose test action includes only `TVTVAppTests` (`project.yml:110–120`); run the core suite separately before shipping grid fixes.

### P2 — Some pre-publication failures leave a partial version stamp

`scripts/release.sh:235,265,290,335–336` and `scripts/version.sh:78–96`:

```bash
scripts/version.sh set "$VER" || die "version stamp failed."
ditto -c -k --sequesterRsrc --keepParent "$APP" "$NOTARIZE_DIR/TVTV.zip"
```

Version stamping writes YAML before XcodeGen. Failures in stamping itself and unguarded packaging commands bypass `abort_release`. A subsequent `minor` run can calculate the wrong version if someone commits the partial stamp. Install cleanup before stamping, restore only version files on pre-commit failure, and document the different recovery path once a release commit/tag has been created. The README's blanket rollback promise is broader than the script can honor after a push.

### P2 — The Rust archive contains objects built for a newer macOS than advertised

`project.yml:5–7,20` sets macOS 14; `scripts/build-rust.sh:52–54` runs plain `cargo build --release`. The current archive contains zstd/custom-label C objects whose `LC_BUILD_VERSION` reports `minos 27.2`; Xcode emitted link warnings while targeting 14.0. This is not proof of an older-host launch failure, but it leaves the compatibility claim unverified. Propagate a real deployment target to Cargo and its C toolchain, inspect the rebuilt archive, and smoke-test the signed app on the supported floor if available.

## Shortcuts and documentation drift

- `RowStore.swift:80,203–207` stores each loaded page and has no eviction. The README's “memory stays flat” claim is true neither for a long browsing session nor for a search that accumulates matches across those pages. Document the measured/supported behavior now; define cache and search retention together before adding eviction.
- `DataSource.swift:146–151,193–195,215–221` sanitizes file names but does not allocate unique aliases or reserve `query_result` / `data_edit`. `CREATE OR REPLACE VIEW` can overwrite a same-name attachment; it can also create a view under a name the coordinator later needs as a table. Reserve internal names (case-insensitively) and define whether repeated attachments are rejected, reused, or disambiguated before changing the behavior.
- `DataGridCoordinator.swift:528–555` invalidates the edited display page, and Undo invalidates the current visible page rather than the page containing the undone row. With sort/filter active, an edit can change row order or membership across pages. This needs a multi-page regression and an explicit scroll/selection policy, not just a different row index.
- `build/release.fish` still advertises an ad-hoc, unnotarized release with ZIP-only distribution; the maintained path is `scripts/release.sh`. The latter's signing doc should also distinguish the entitlement-free app target from the sandboxed Quick Look extension (`project.yml:99`).

## Recommended priority order

1. Protect edit/write identity and preserve the previous file and SQL result on failure.
2. Fix filter and file-open contracts and guard shortened page reads; add real-engine regression tests.
3. Make the release gate reproducible, address deployment-target warnings, and verify the release artifacts before publishing `v1.1.0`.
4. Keep wider cache policy and alias/selection design decisions explicit rather than bundling a grid rewrite into the release.

## v1.1.0 remediation

| Finding | Change and regression coverage |
|---|---|
| Edit identity and stale pages | The grid targets a private per-row key, filters it out of normal grid/export projections, and rebuilds edited pages after an edit or Undo. Coordinator tests exercise duplicate/custom source keys, sorted edits across a page boundary, changed filter membership, and Undo after scrolling. App tests verify the export schema and Dataset-JSON save/reload order. |
| Failed replacements and alias collisions | Opens and SQL result replacement validate inside catalog transactions. Tests reopen after errors, query both the previous alias and catalog, and check case-insensitive alias collisions and reserved names. |
| DuckDB schema lookup | App and Quick Look use the same schema-qualified base-table discovery, tested with a view and a table in a non-default schema. |
| NULL filters and short pages | SQL NULL and literal `(null)` have distinct filter values. Tests assert kept rows for both; a shrinking/empty page regression proves out-of-range access returns no row. |
| Vortex picker and tests | One format registry drives open/attach capabilities. The app tests read the tracked synthetic Vortex fixture, with generation instructions alongside it. |
| Release gate, rollback and legacy script | App/core/Rust checks precede stamping. Shell regressions simulate stamp, packaging and suite failures, a successful dry run, and a stale archive. The fish command delegates to the notarized path. |
| macOS deployment target | Cargo gets the configured target, and the release checks the archive's Mach-O minimum versions. Rebuilt and inspected the archive: no object has a minimum above macOS 14. This is not a runtime test on macOS 14. |
| Memory and signing documentation | The README no longer promises flat memory during browsing and distinguishes Quick Look's entitlements from the app's. Page retention and Find scope are unchanged. |

The signed release script remains the final gate: all suites must pass, the app and DMG must both be notarized and stapled, and both assets must be published under `v1.1.0`.
