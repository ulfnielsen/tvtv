import Foundation

/// Formats grid rows as tab-separated text for the pasteboard — the format
/// Excel, Numbers, Google Sheets and most text editors accept on paste.
///
/// NULL is written as an empty field. A field containing a tab, newline,
/// carriage return or double quote is wrapped in double quotes with inner
/// quotes doubled (the convention spreadsheets use for TSV paste), so a
/// multi-line cell stays one cell.
public enum RowClipboard {

    /// Upper bound on rows copied in one go: a ⌘A on a 60M-row file would
    /// otherwise build gigabytes of text on the main thread.
    public static let maxRows = 100_000

    public static func text(from rowSource: GridRowSource, selection: IndexSet,
                            layout: ColumnLayout, includeHeader: Bool) -> String? {
        guard !selection.isEmpty else { return nil }
        var capped = IndexSet()
        for run in selection.rangeView {
            let room = maxRows - capped.count
            if room <= 0 { break }
            capped.insert(integersIn: run.lowerBound..<min(run.upperBound, run.lowerBound + room))
        }
        let order = (0..<layout.columnCount).map { layout.sourceIndex(displayIndex: $0) }
        let names = rowSource.columns
        let header = includeHeader ? order.map { $0 < names.count ? names[$0] : "" } : nil
        let rows = rowSource.rows(at: capped).map { cells in
            order.map { $0 < cells.count ? cells[$0] : .null }
        }
        return tsv(header: header, rows: rows)
    }

    public static func tsv(header: [String]?, rows: [[Cell]]) -> String {
        var lines: [String] = []
        lines.reserveCapacity(rows.count + 1)
        if let header {
            lines.append(header.map(field).joined(separator: "\t"))
        }
        for row in rows {
            lines.append(row.map { cell in
                switch cell {
                case .null: return ""
                case .text(let s): return field(s)
                }
            }.joined(separator: "\t"))
        }
        return lines.joined(separator: "\n")
    }

    private static func field(_ s: String) -> String {
        guard s.contains(where: { $0 == "\t" || $0 == "\n" || $0 == "\r" || $0 == "\"" }) else { return s }
        return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
