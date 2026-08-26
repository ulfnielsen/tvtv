import DuckDB
import Foundation
import TVTVCore

// End-to-end: generate a real parquet file, then drive it through the SAME
// RowStore paging engine and FilePreview reader the macOS app uses.
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tvtv_linux_demo.parquet")
let db = try Database(store: .inMemory)
let conn = try db.connect()

let rowCount = 5_000_000
print("generating \(rowCount) rows -> \(tmp.lastPathComponent)")
try conn.execute("""
    COPY (SELECT i AS id, ('row_' || i) AS label,
                 CASE WHEN i % 7 = 0 THEN NULL ELSE ('note_' || (i % 1000)) END AS note,
                 (i * 1.5) AS score
          FROM range(\(rowCount)) AS t(i))
    TO '\(tmp.path)' (FORMAT PARQUET)
    """)
let bytes = (try FileManager.default.attributesOfItem(atPath: tmp.path)[.size] as? Int) ?? 0
print("wrote \(bytes / 1_048_576) MB\n")

// 1. FilePreview -- the QuickLook/preview path
let preview = try FilePreview.load(url: tmp, rowCap: 3)
print("FilePreview: \(preview.totalRowCount) rows, columns:",
      preview.columns.map { "\($0.name):\($0.type)" }.joined(separator: ", "))
print("  first row:", preview.rows[0].map { $0 ?? "NULL" })

// 2. RowStore -- the virtualized paging engine
try conn.execute("CREATE VIEW data AS SELECT * FROM read_parquet('\(tmp.path)')")
let total = try Int(conn.query("SELECT count(*) FROM data")[0].cast(to: Int64.self)[0]!)

func page(_ label: String, spec: QuerySpec, probe: Int) {
    let store = RowStore(connection: conn, view: "data", pageSize: 10_000, spec: spec)
    // Page loads run OFF the caller's thread and report via onPageLoaded --
    // exactly how the grid consumes it. Block until the page actually lands.
    let landed = DispatchSemaphore(value: 0)
    store.onPageLoaded = { _ in landed.signal() }
    let clock = ContinuousClock()
    var row: [Cell]?
    let elapsed = clock.measure {
        store.ensureLoaded(around: probe)
        _ = landed.wait(timeout: .now() + 60)
        row = store.row(at: probe)
    }
    let rendered = (row ?? []).map { cell -> String in
        switch cell { case .text(let t): return t; case .null: return "NULL" }
    }
    let secs: Double = Double(elapsed.components.seconds)
    let attos: Double = Double(elapsed.components.attoseconds)
    let ms: Double = secs * 1000.0 + attos / 1e15
    let name: String = label.padding(toLength: 26, withPad: " ", startingAt: 0)
    let count: String = String(store.totalRowCount).padding(toLength: 10, withPad: " ", startingAt: 0)
    let timing: String = String(format: "%8.1f ms  ", ms)
    let cells: String = rendered.isEmpty ? "<no row>" : rendered.joined(separator: " | ")
    print("  " + name + "rows=" + count + timing + cells)
}

print("\nRowStore paging over \(total) rows:")
page("cold read, first page", spec: .init(), probe: 0)
page("random deep seek", spec: .init(), probe: 3_141_592)
page("jump to last row", spec: .init(), probe: total - 1)
page("filtered (note IS NULL)", spec: .init(whereClause: " WHERE note IS NULL"), probe: 0)
page("sorted DESC", spec: .init(orderBy: " ORDER BY \"id\" DESC"), probe: 0)

try? FileManager.default.removeItem(at: tmp)
print("\nOK -- ported engine read a real parquet file on Linux.")
