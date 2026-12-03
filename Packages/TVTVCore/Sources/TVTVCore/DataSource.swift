import DuckDB
import Foundation

/// Shared file-open flow: turns a file URL into a queryable DuckDB view named
/// `data` and the `[ColumnInfo]` the `DataGridCoordinator` needs.
///
/// The SQL templates used for each supported format:
///
/// - parquet → `CREATE OR REPLACE VIEW data AS SELECT * FROM read_parquet('<path>')`
/// - csv/tsv → `CREATE OR REPLACE VIEW data AS SELECT * FROM read_csv('<path>', auto_detect=true)`
/// - .duckdb/.db → `ATTACH '<path>' AS <alias> (READ_ONLY)`, then expose the
///   first user table as `data`.
///
/// One catalog transaction replaces the file view and alias on each open.
/// A failed replacement leaves the previous file and attached catalog intact.
///
/// Vortex (`.vtx`/`.vortex`) is transcoded to a temporary Parquet via the Rust
/// reader (`VortexReader`) — DuckDB can't read Vortex natively — then paged
/// like any other Parquet.
public enum DataSource {
    private enum Format {
        case parquet, delimited, duckdb, vortex, datasetJSON

        var canAttach: Bool {
            switch self {
            case .parquet, .delimited, .datasetJSON: return true
            case .duckdb, .vortex: return false
            }
        }
    }

    private static let formats: [String: Format] = [
        "parquet": .parquet, "csv": .delimited, "tsv": .delimited,
        "duckdb": .duckdb, "db": .duckdb, "vtx": .vortex, "vortex": .vortex,
        "json": .datasetJSON, "ndjson": .datasetJSON,
    ]

    public static let openableExtensions: [String] = formats.keys.sorted()
    public static let attachableExtensions: [String] = formats.filter { $0.value.canAttach }.keys.sorted()

    /// The result of opening a file: the view name to page over, its columns,
    /// and a friendly alias view named after the file (so the SQL editor can
    /// reference the current table by its file name, e.g. `SELECT * FROM
    /// clinical_like`, in addition to the fixed `data`). The alias is distinct
    /// from other session names, even when the file names match.
    public struct Opened {
        public let viewName: String
        public let columns: [ColumnInfo]
        public let tableAlias: String?
        /// Parsed CDISC metadata when the file is Dataset-JSON — retained so
        /// Save can re-serialize it verbatim. `nil` for every other format.
        public let datasetJSON: DatasetJSON.Metadata?
        /// The temporary transcoded Parquet backing `data` for
        /// conversion-based formats (Vortex, Dataset-JSON). The caller owns
        /// deleting it once it stops paging over it (e.g. on the next open).
        public let tempParquetURL: URL?
        /// Non-fatal problem worth showing the user (e.g. a Dataset-JSON
        /// whose declared record count doesn't match its rows).
        public let warning: String?
    }

    public enum OpenError: LocalizedError {
        case unsupportedExtension(String)
        case noTablesInDatabase
        case underlying(String)

        public var errorDescription: String? {
            switch self {
            case .unsupportedExtension(let ext):
                return "Unsupported file type: .\(ext)"
            case .noTablesInDatabase:
                return "The database contains no tables to display."
            case .underlying(let message):
                return message
            }
        }
    }

    /// The fixed view name the app pages over.
    public static let viewName = "data"

    /// Catalog alias used for the active `.duckdb`/`.db` file.
    private static let attachedDBAlias = "attached_db"

    /// Open `url` on `connection`, creating/replacing the `data` view and
    /// returning its columns. Runs synchronously (the SQL is DDL + a schema
    /// probe; the row pages load lazily via `RowStore`).
    public static func open(url: URL, connection: Connection, replacingAlias: String? = nil) throws -> Opened {
        let ext = url.pathExtension.lowercased()
        guard let format = formats[ext] else { throw OpenError.unsupportedExtension(ext) }
        let path = escapedLiteral(url.path)
        let source: String?
        var datasetJSON: DatasetJSON.Metadata?
        var tempParquetURL: URL?
        var warning: String?

        switch format {
        case .parquet:
            source = "read_parquet('\(path)')"
        case .delimited:
            source = "read_csv('\(path)', auto_detect=true)"
        case .duckdb:
            source = nil
        case .vortex:
            // DuckDB can't read Vortex natively, so transcode to a temporary
            // Parquet (via the Rust reader) and page over that — real types,
            // full paging. The temp file lives in the OS temp dir.
            let parquet = try VortexReader.convertToParquet(url)
            tempParquetURL = parquet
            source = "read_parquet('\(escapedLiteral(parquet.path))')"
        case .datasetJSON:
            // Dataset-JSON (CDISC). DuckDB's JSON extension reads the file,
            // but not its columns-metadata + positional row-arrays shape
            // directly — transcode to a temporary Parquet (same pattern as
            // Vortex) and page over that.
            let conversion: DatasetJSON.Conversion
            do {
                conversion = try DatasetJSON.convertToParquet(url: url)
            } catch let error as DatasetJSON.ReadError {
                throw OpenError.underlying(
                    error.errorDescription ?? "Could not read Dataset-JSON file.")
            }
            datasetJSON = conversion.metadata
            tempParquetURL = conversion.parquetURL
            warning = conversion.warning
            source = "read_parquet('\(escapedLiteral(conversion.parquetURL.path))')"
        }

        var labels: [String: String] = [:]
        if let datasetJSON {
            for column in datasetJSON.columns where !column.label.isEmpty {
                labels[column.name] = column.label
            }
        } else if format == .parquet {
            labels = ParquetColumnLabels.read(from: url)
        }
        do {
            return try inCatalogTransaction(on: connection) {
                if let replacingAlias {
                    try connection.execute("DROP VIEW IF EXISTS \(quotedIdentifier(replacingAlias))")
                }
                let attachments = try connection.query(
                    "SELECT 1 FROM duckdb_databases() WHERE database_name = '\(attachedDBAlias)'")
                if attachments.rowCount > 0 {
                    try connection.execute("DETACH \(quotedIdentifier(attachedDBAlias))")
                }
                if let source {
                    try createDataView(from: source, connection: connection)
                } else {
                    try attachDatabaseAsDataView(path: path, connection: connection)
                }
                let columns = try columnInfos(forView: viewName, connection: connection, labels: labels)
                let alias = try availableAlias(for: url, on: connection)
                try connection.execute(
                    "CREATE VIEW \(quotedIdentifier(alias)) AS SELECT * FROM \(quotedIdentifier(viewName))")
                return Opened(viewName: viewName, columns: columns, tableAlias: alias,
                              datasetJSON: datasetJSON, tempParquetURL: tempParquetURL, warning: warning)
            }
        } catch {
            if let tempParquetURL { try? FileManager.default.removeItem(at: tempParquetURL) }
            throw error
        }
    }

    /// Attach `url` as an ADDITIONAL named view (distinct from the main `data`
    /// view), so it can be referenced — e.g. joined — from the SQL editor.
    /// Returns the created view name (the file's base name, sanitized to a
    /// valid, available identifier).
    public static func attach(url: URL, connection: Connection) throws -> String {
        let ext = url.pathExtension.lowercased()
        guard let format = formats[ext] else { throw OpenError.unsupportedExtension(ext) }
        let path = escapedLiteral(url.path)
        let source: String
        var tempParquetURL: URL?
        switch format {
        case .parquet: source = "read_parquet('\(path)')"
        case .delimited: source = "read_csv('\(path)', auto_detect=true)"
        case .datasetJSON:
            // Dataset-JSON: transcode like `open` does. The temp parquet
            // lives as long as the attached view might be queried (the
            // session), so it is left to the OS temp-dir cleanup.
            do {
                let conversion = try DatasetJSON.convertToParquet(url: url)
                tempParquetURL = conversion.parquetURL
                source = "read_parquet('\(escapedLiteral(conversion.parquetURL.path))')"
            } catch let error as DatasetJSON.ReadError {
                throw OpenError.underlying(
                    error.errorDescription ?? "Could not read Dataset-JSON file.")
            }
        case .duckdb, .vortex: throw OpenError.unsupportedExtension(ext)
        }
        do {
            let name = try availableAlias(for: url, on: connection)
            try connection.execute(
                "CREATE VIEW \(quotedIdentifier(name)) AS SELECT * FROM \(source)")
            return name
        } catch {
            if let tempParquetURL { try? FileManager.default.removeItem(at: tempParquetURL) }
            throw OpenError.underlying("Could not attach file: \(error)")
        }
    }

    /// After a Dataset-JSON save, re-point `data` at a fresh parquet snapshot
    /// of the just-saved edit table. Unlike parquet/csv (whose `data` view
    /// re-reads the file on every page), a transcoded format's `data` keeps
    /// serving the open-time snapshot — without this refresh, leaving edit
    /// mode visibly reverts the edit and a LATER save (data_edit is
    /// re-materialized from `data`) silently writes pre-save data back over
    /// the file. Returns the fresh temp parquet; the caller owns deleting the
    /// previous one.
    public static func refreshTranscodedDataView(fromEditTable editTable: String, connection: Connection,
                                          rowKeyColumn: String = "rowid") throws -> URL {
        let fresh = FileManager.default.temporaryDirectory
            .appendingPathComponent("tvtv-datasetjson-\(UUID().uuidString).parquet")
        let key = quotedIdentifier(rowKeyColumn)
        let projection = rowKeyColumn == "rowid" ? "*" : "* EXCLUDE (\(key))"
        do {
            try connection.execute(
                "COPY (SELECT \(projection) FROM \(quotedIdentifier(editTable)) ORDER BY \(key)) "
                + "TO '\(escapedLiteral(fresh.path))' (FORMAT PARQUET)")
            try createDataView(from: "read_parquet('\(escapedLiteral(fresh.path))')", connection: connection)
        } catch {
            try? FileManager.default.removeItem(at: fresh)
            throw OpenError.underlying("Could not refresh the view of the saved file: \(error)")
        }
        return fresh
    }

    /// Write a grid view in source order without exposing its internal edit key.
    public static func write(view: String, metadata: DatasetJSON.Metadata?, connection: Connection,
                             to url: URL, editRowKey: String? = nil, format: String? = nil) throws {
        let ext = format ?? url.pathExtension.lowercased()
        let quotedView = quotedIdentifier(view)
        if ext == "json" || ext == "ndjson" {
            guard let metadata else {
                throw OpenError.underlying("Saving as Dataset-JSON needs a file opened as Dataset-JSON. Choose .parquet or .csv instead.")
            }
            if let editRowKey {
                try DatasetJSON.write(view: view, metadata: metadata, connection: connection,
                                      to: url, rowKeyColumn: editRowKey)
            } else {
                let snapshot = "dataset_json_save_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
                let quotedSnapshot = quotedIdentifier(snapshot)
                try connection.execute("CREATE TEMP TABLE \(quotedSnapshot) AS SELECT * FROM \(quotedView)")
                defer { try? connection.execute("DROP TABLE \(quotedSnapshot)") }
                try DatasetJSON.write(view: snapshot, metadata: metadata, connection: connection, to: url)
            }
            return
        }

        let options: String
        switch ext {
        case "parquet": options = "FORMAT PARQUET"
        case "csv": options = "FORMAT CSV, HEADER"
        case "tsv": options = "FORMAT CSV, HEADER, DELIMITER '\t'"
        default:
            throw OpenError.underlying("Saving as .\(url.pathExtension) isn't supported. Choose .parquet or .csv instead.")
        }
        let select: String
        if let editRowKey {
            let key = quotedIdentifier(editRowKey)
            select = "SELECT * EXCLUDE (\(key)) FROM \(quotedView) ORDER BY \(key)"
        } else {
            select = "SELECT * FROM \(quotedView)"
        }
        try connection.execute("COPY (\(select)) TO '\(escapedLiteral(url.path))' (\(options))")
    }

    /// Turn a file base-name into a safe SQL identifier (letters/digits/`_`,
    /// leading letter), avoiding a clash with the primary `data` view.
    private static func sanitizedViewName(_ base: String) -> String {
        var s = String(base.map { $0.isLetter || $0.isNumber || $0 == "_" ? $0 : "_" })
        if s.isEmpty || !(s.first?.isLetter ?? false) { s = "t_" + s }
        if s == viewName { s = "t_" + s }
        return s
    }

    /// DuckDB identifiers fold ASCII letters even when quoted.
    private static func identifierKey(_ name: String) -> String {
        String(decoding: name.utf8.map { (65...90).contains($0) ? $0 + 32 : $0 }, as: UTF8.self)
    }

    private static func availableAlias(for url: URL, on connection: Connection) throws -> String {
        let names = try connection.query("""
            SELECT table_name FROM duckdb_tables()
            UNION SELECT view_name FROM duckdb_views()
            UNION SELECT database_name FROM duckdb_databases()
            """)
        let name = names[0].cast(to: String.self)
        let used = Set((0..<names.rowCount).compactMap { name[$0].map(identifierKey) })
            .union([viewName, attachedDBAlias, DataGridCoordinator.editView, DataGridCoordinator.queryResultView])
        let base = sanitizedViewName(url.deletingPathExtension().lastPathComponent)
        if !used.contains(identifierKey(base)) { return base }
        var suffix = 2
        while used.contains(identifierKey("\(base)_\(suffix)")) { suffix += 1 }
        return "\(base)_\(suffix)"
    }

    // MARK: - View creation

    private static func inCatalogTransaction<T>(on connection: Connection, _ body: () throws -> T) throws -> T {
        try connection.execute("BEGIN TRANSACTION")
        do {
            let result = try body()
            try connection.execute("COMMIT")
            return result
        } catch {
            try? connection.execute("ROLLBACK")
            throw error
        }
    }

    private static func createDataView(from source: String, connection: Connection) throws {
        do {
            try connection.execute(
                "CREATE OR REPLACE VIEW \(quotedIdentifier(viewName)) AS SELECT * FROM \(source)")
        } catch {
            throw OpenError.underlying("Could not open file: \(error)")
        }
    }

    /// Attach the database read-only and expose its first base table.
    private static func attachDatabaseAsDataView(path: String, connection: Connection) throws {
        do {
            try connection.execute("ATTACH '\(path)' AS \(quotedIdentifier(attachedDBAlias)) (READ_ONLY)")
        } catch {
            throw OpenError.underlying("Could not attach database: \(error)")
        }

        guard let table = try FilePreview.firstBaseTable(in: attachedDBAlias, connection: connection) else {
            throw OpenError.noTablesInDatabase
        }
        let source = [attachedDBAlias, table.schema, table.name].map(quotedIdentifier).joined(separator: ".")
        try createDataView(from: source, connection: connection)
    }

    // MARK: - Schema → ColumnInfo

    private static func columnInfos(forView view: String, connection: Connection,
                                    labels: [String: String]) throws -> [ColumnInfo] {
        let sql = "SELECT * FROM \(quotedIdentifier(view)) LIMIT 0"
        guard let result = try? connection.query(sql) else {
            throw OpenError.underlying("Could not read schema for view \"\(view)\".")
        }
        return (0..<Int(result.columnCount)).map { index in
            let name = result.columnName(at: DBInt(index))
            return ColumnInfo(
                name: name,
                sourceIndex: index,
                type: ColumnInfo.sqlTypeName(for: result[DBInt(index)].underlyingDatabaseType),
                label: labels[name]
            )
        }
    }

    // MARK: - Escaping

    /// Escape a value destined for a single-quoted SQL string literal.
    private static func escapedLiteral(_ value: String) -> String {
        value.replacingOccurrences(of: "'", with: "''")
    }

    /// Quote a SQL identifier (double-quote, doubling any embedded quotes).
    private static func quotedIdentifier(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
