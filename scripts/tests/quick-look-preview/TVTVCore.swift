import Foundation

// Only the readers are fixtures. The test compiles the shipping controller.
public struct FilePreview: Sendable {
    public struct Column: Sendable {
        public let name: String
        public let type: String
        public let label: String?

        public init(name: String, type: String, label: String? = nil) {
            self.name = name
            self.type = type
            self.label = label
        }
    }

    public let columns: [Column]
    public let rows: [[String?]]
    public let totalRowCount: Int
    public var truncated: Bool { totalRowCount > rows.count }

    public static let releaseSlowRead = DispatchSemaphore(value: 0)

    public static func load(url: URL, rowCap: Int) throws -> FilePreview {
        precondition(!Thread.isMainThread && rowCap == 200)
        switch url.lastPathComponent {
        case "wide.csv":
            return FilePreview(
                columns: [Column(name: "row", type: "BIGINT"), Column(name: "name", type: "VARCHAR")]
                    + (0..<6).map { Column(name: "column_\($0)", type: "VARCHAR") }
                    + [Column(name: String(repeating: "wide", count: 2000), type: "VARCHAR")],
                rows: (0..<rowCap).map { row in
                    [String(row), nil] + Array(repeating: String(repeating: "<&>", count: 2000), count: 7)
                },
                totalRowCount: 250)
        case "labeled.parquet":
            return FilePreview(columns: [Column(name: "id", type: "BIGINT", label: "Subject Identifier"),
                                         Column(name: "sex", type: "VARCHAR"),
                                         Column(name: "age", type: "BIGINT", label: "Âge à la visite")],
                               rows: [["1", "F", "42"]], totalRowCount: 1)
        case "empty.duckdb":
            return FilePreview(columns: [Column(name: "empty", type: "BOOLEAN")], rows: [], totalRowCount: 0)
        case "slow.parquet":
            releaseSlowRead.wait()
            return FilePreview(columns: [Column(name: "stale", type: "BIGINT")], rows: [["1"]], totalRowCount: 1)
        case "bad.tsv", "discarded.tsv":
            throw BadFile()
        default:
            preconditionFailure("Unexpected FilePreview request: \(url)")
        }
    }

    private struct BadFile: LocalizedError {
        var errorDescription: String? { "Invalid <header> & inconsistent columns.\nCheck the source file." }
    }
}

public enum VortexReader {
    public static func loadPreview(url: URL, rowCap: Int) throws -> FilePreview {
        precondition(!Thread.isMainThread && rowCap == 200 && url.lastPathComponent == "latest.vtx")
        return FilePreview(columns: [.init(name: "latest", type: "utf8")], rows: [["read me"]], totalRowCount: 1)
    }
}
