import DuckDB
import Foundation
import TVTVCore

// A thin command-line front end over the ported TVTVCore. This is NOT the
// Linux GUI -- it exists so the engine can be pointed at real files while the
// GTK4 view layer is still being built.
//
//   tvtv-linux <file> [--rows N] [--sql "SELECT ..."]
//   tvtv-linux --bench [--rows N]        synthetic paging benchmark
//   tvtv-linux --gen <file> [--rows N]   write a parquet fixture
//   tvtv-linux --vortex-preview <file.vtx>   VortexReader.loadPreview

let usage = """
usage:
  tvtv-linux <file> [--rows N] [--sql "SELECT ..."]
  tvtv-linux --bench [--rows N]
  tvtv-linux --gen <file> [--rows N]
  tvtv-linux --vortex-preview <file.vtx> [--rows N]

supported: .parquet  .csv  .tsv  .duckdb  .db  .vtx
"""

// MARK: - argument parsing

var args = Array(CommandLine.arguments.dropFirst())
func takeFlag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i)
    return true
}
func takeValue(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let v = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return v
}

// Exercises VortexReader.loadPreview -- the other half of the Rust FFI, which
// the transcode path (convertToParquet) never touches.
let wantsVortexPreview = takeFlag("--vortex-preview")
let wantsBench = takeFlag("--bench")
let genPath = takeValue("--gen")
let sqlArg = takeValue("--sql")
let rowLimit = Int(takeValue("--rows") ?? "") ?? (wantsBench || genPath != nil ? 1_000_000 : 20)

// MARK: - helpers

/// Mirrors FilePreview's dispatch so RowStore can page the same file.
/// Temp parquet transcoded from a .vtx input, if any.
var vortexTemporary: URL?

/// Vortex is not readable by DuckDB, so `.vtx` is transcoded to a temporary
/// parquet first; every other format is opened directly.
func resolve(_ url: URL) throws -> URL {
    switch url.pathExtension.lowercased() {
    case "vtx", "vortex":
        let parquet = try VortexReader.convertToParquet(url)
        vortexTemporary = parquet
        return parquet
    default:
        return url
    }
}

func attach(_ conn: Connection, _ url: URL) throws {
    let path = url.path.replacingOccurrences(of: "'", with: "''")
    switch url.pathExtension.lowercased() {
    case "parquet":
        try conn.execute("CREATE VIEW data AS SELECT * FROM read_parquet('\(path)')")
    case "csv", "tsv":
        try conn.execute("CREATE VIEW data AS SELECT * FROM read_csv('\(path)', auto_detect=true)")
    case "duckdb", "db":
        try conn.execute("ATTACH '\(path)' AS src (READ_ONLY)")
        let t = try conn.query("SELECT table_name FROM information_schema.tables "
                               + "WHERE table_catalog = 'src' ORDER BY table_name LIMIT 1")
        guard t.rowCount > 0, let name = t[0].cast(to: String.self)[0] else {
            throw Failure("no tables in database")
        }
        let quoted = name.replacingOccurrences(of: "\"", with: "\"\"")
        try conn.execute("CREATE VIEW data AS SELECT * FROM src.\"\(quoted)\"")
    default:
        throw Failure("unsupported extension: .\(url.pathExtension)")
    }
}

struct Failure: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

func render(_ cell: Cell) -> String {
    switch cell {
    case .null: return "NULL"
    case .text(let t): return t
    }
}

/// Column-aligned table, truncating very wide cells so output stays readable.
func printTable(headers: [String], rows: [[String]]) {
    let cap = 40
    func clip(_ s: String) -> String {
        s.count <= cap ? s : String(s.prefix(cap - 1)) + "\u{2026}"
    }
    let head = headers.map(clip)
    let body = rows.map { $0.map(clip) }
    var widths = head.map { $0.count }
    for row in body {
        for (i, cell) in row.enumerated() where i < widths.count {
            widths[i] = max(widths[i], cell.count)
        }
    }
    func line(_ cells: [String]) -> String {
        var parts: [String] = []
        for (i, cell) in cells.enumerated() where i < widths.count {
            parts.append(cell.padding(toLength: widths[i], withPad: " ", startingAt: 0))
        }
        return "  " + parts.joined(separator: "  ")
    }
    print(line(head))
    print("  " + widths.map { String(repeating: "-", count: $0) }.joined(separator: "  "))
    for row in body { print(line(row)) }
}

/// Blocks until RowStore's background page load lands.
func loadPage(_ store: RowStore, around index: Int) {
    let landed = DispatchSemaphore(value: 0)
    store.onPageLoaded = { _ in landed.signal() }
    store.ensureLoaded(around: index)
    _ = landed.wait(timeout: .now() + 120)
}

// MARK: - modes

func generate(to path: String, rows: Int) throws {
    let db = try Database(store: .inMemory)
    let conn = try db.connect()
    let escaped = path.replacingOccurrences(of: "'", with: "''")
    print("generating \(rows) rows -> \(path)")
    try conn.execute("""
        COPY (SELECT i AS id, ('row_' || i) AS label,
                     CASE WHEN i % 7 = 0 THEN NULL ELSE ('note_' || (i % 1000)) END AS note,
                     (i * 1.5) AS score
              FROM range(\(rows)) AS t(i))
        TO '\(escaped)' (FORMAT PARQUET)
        """)
    let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
    print("wrote \((size ?? 0) / 1_048_576) MB")
}

func inspect(_ original: URL) throws {
    let url = try resolve(original)
    defer { if let t = vortexTemporary { try? FileManager.default.removeItem(at: t) } }
    let preview = try FilePreview.load(url: url, rowCap: 1)
    let sizeAttr = try? FileManager.default.attributesOfItem(atPath: original.path)[.size] as? Int
    let mb = Double(sizeAttr.flatMap { $0 } ?? 0) / 1_048_576.0
    print("\(original.lastPathComponent)  —  \(preview.totalRowCount) rows, "
          + "\(preview.columns.count) columns, " + String(format: "%.1f MB", mb))
    print()
    printTable(headers: ["column", "type"], rows: preview.columns.map { [$0.name, $0.type] })

    let db = try Database(store: .inMemory)
    let conn = try db.connect()
    try attach(conn, url)

    if let sql = sqlArg {
        print("\n\(sql)\n")
        // DuckDB's Swift bindings only cast a column to String when it really
        // is VARCHAR, so -- exactly as RowStore does for the grid -- project
        // every column through ::VARCHAR rather than casting on the Swift side.
        // Statements that do not produce a result set (COPY, ATTACH, CREATE,
        // and multi-statement scripts) cannot be wrapped in a view -- run them
        // directly and report completion instead of printing a table.
        do {
            try conn.execute("CREATE OR REPLACE TEMP VIEW _q AS \(sql)")
        } catch {
            try conn.execute(sql)
            print("  OK")
            return
        }
        let schema = try conn.query("SELECT * FROM _q LIMIT 0")
        let cols = (0..<Int(schema.columnCount)).map { schema.columnName(at: DBInt($0)) }
        guard !cols.isEmpty else { print("  (no columns)"); return }
        let projection = cols.map { "\"\($0)\"::VARCHAR" }.joined(separator: ", ")
        let result = try conn.query("SELECT \(projection) FROM _q LIMIT \(rowLimit)")
        var rows: [[String]] = []
        for r in 0..<Int(result.rowCount) {
            var row: [String] = []
            for c in 0..<Int(result.columnCount) {
                row.append(result[DBInt(c)].cast(to: String.self)[DBInt(r)] ?? "NULL")
            }
            rows.append(row)
        }
        printTable(headers: cols, rows: rows)
        let total = try conn.query("SELECT count(*) FROM _q")
        let n = total[0].cast(to: Int64.self)[0] ?? 0
        print("\n  \(rows.count) of \(n) row(s)")
        return
    }

    // Page through the real RowStore, the same engine the grid uses.
    let store = RowStore(connection: conn, view: "data", pageSize: 10_000)
    guard store.totalRowCount > 0 else { print("\n(empty)"); return }
    let clock = ContinuousClock()
    let elapsed = clock.measure { loadPage(store, around: 0) }
    let count = min(rowLimit, store.totalRowCount)
    var rows: [[String]] = []
    for i in 0..<count {
        guard let cells = store.row(at: i) else { continue }
        rows.append(cells.map(render))
    }
    print()
    printTable(headers: preview.columns.map { $0.name }, rows: rows)
    let secs = Double(elapsed.components.seconds)
    let attos = Double(elapsed.components.attoseconds)
    let ms = secs * 1000.0 + attos / 1e15
    print()
    print("  showing \(count) of \(store.totalRowCount) rows"
          + String(format: "  (page loaded in %.1f ms)", ms))
}

func bench(rows: Int) throws {
    let tmp = FileManager.default.temporaryDirectory
        .appendingPathComponent("tvtv_bench.parquet")
    try generate(to: tmp.path, rows: rows)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let db = try Database(store: .inMemory)
    let conn = try db.connect()
    try attach(conn, tmp)
    print("\nRowStore paging over \(rows) rows:")
    func probe(_ label: String, spec: QuerySpec, at index: Int) {
        let store = RowStore(connection: conn, view: "data", pageSize: 10_000, spec: spec)
        let clock = ContinuousClock()
        var row: [Cell]?
        let elapsed = clock.measure {
            loadPage(store, around: index)
            row = store.row(at: index)
        }
        let secs = Double(elapsed.components.seconds)
        let attos = Double(elapsed.components.attoseconds)
        let ms = secs * 1000.0 + attos / 1e15
        let name = label.padding(toLength: 26, withPad: " ", startingAt: 0)
        let n = String(store.totalRowCount).padding(toLength: 10, withPad: " ", startingAt: 0)
        let cells = (row ?? []).map(render).joined(separator: " | ")
        print("  " + name + "rows=" + n + String(format: "%8.1f ms  ", ms)
              + (cells.isEmpty ? "<no row>" : cells))
    }
    probe("cold read, first page", spec: .init(), at: 0)
    probe("random deep seek", spec: .init(), at: rows / 2 + 41_592)
    probe("jump to last row", spec: .init(), at: rows - 1)
    probe("filtered (note IS NULL)", spec: .init(whereClause: " WHERE note IS NULL"), at: 0)
    probe("sorted DESC", spec: .init(orderBy: " ORDER BY \"id\" DESC"), at: 0)
}

// MARK: - main

do {
    if let path = genPath {
        try generate(to: path, rows: rowLimit)
    } else if wantsBench {
        try bench(rows: rowLimit)
    } else if wantsVortexPreview, let file = args.first {
        let preview = try VortexReader.loadPreview(url: URL(fileURLWithPath: file), rowCap: rowLimit)
        print("vortex preview: \(preview.totalRowCount) rows, "
              + "\(preview.columns.count) columns, truncated=\(preview.truncated)")
        printTable(headers: preview.columns.map { "\($0.name):\($0.type)" },
                   rows: preview.rows.map { $0.map { $0 ?? "NULL" } })
    } else if let file = args.first {
        try inspect(URL(fileURLWithPath: file))
    } else {
        print(usage)
        exit(2)
    }
} catch {
    FileHandle.standardError.write(Data("tvtv-linux: \(error.localizedDescription)\n".utf8))
    exit(1)
}
