import Cocoa
import Quartz
import TVTVCore

/// A read-only Quick Look preview using the same file readers and grid as TVTV.
final class PreviewViewController: NSViewController, QLPreviewingController {
    private static let rowCap = 200
    private var latestRequest: UUID?

    override var nibName: NSNib.Name? { nil }

    override func loadView() {
        view = NSView()
    }

    func preparePreviewOfFile(at url: URL, completionHandler handler: @escaping (Error?) -> Void) {
        // Quick Look calls this on the main thread and displays its own loading indicator.
        let request = UUID()
        latestRequest = request
        present(nil)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try Self.loadPreview(at: url, rowCap: Self.rowCap) }
            DispatchQueue.main.async { [weak self] in
                // Always finish the request, but never replace a newer preview.
                if let self, self.latestRequest == request {
                    switch result {
                    case .success(let preview):
                        self.present(Self.previewView(preview))
                    case .failure(let error):
                        self.present(Self.errorView(message: error.localizedDescription))
                    }
                }
                handler(nil)
            }
        }
    }

    private nonisolated static func loadPreview(at url: URL, rowCap: Int) throws -> FilePreview {
        switch url.pathExtension.lowercased() {
        case "vtx", "vortex":
            return try VortexReader.loadPreview(url: url, rowCap: rowCap)
        default:
            return try FilePreview.load(url: url, rowCap: rowCap)
        }
    }

    private func present(_ content: NSView?) {
        view.subviews = []
        guard let content else { return }
        content.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            content.topAnchor.constraint(equalTo: view.topAnchor),
            content.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    private static func previewView(_ preview: FilePreview) -> NSView {
        let source = PreviewRows(preview)
        let layout = ColumnLayout(columnNames: source.columns)
        let grid = GridTableView(rowStore: source, columnLayout: layout, showsMinimap: false)
        let labels = preview.columns.enumerated().reduce(into: [Int: String]()) { labels, item in
            labels[item.offset] = item.element.label
        }
        let header = GridTableHeaderView(columnLayout: layout, columnNames: source.columns,
                                         columnTypes: preview.columns.map(\.type), columnLabels: labels,
                                         allowsColumnInteraction: false)
        let container = GridContainerView()
        container.install(header: header, grid: grid)
        container.translatesAutoresizingMaskIntoConstraints = false

        let count = preview.truncated ? "Showing \(preview.rows.count) of \(preview.totalRowCount)" : "\(preview.totalRowCount)"
        let footer = NSTextField(labelWithString: "\(count) rows · \(preview.columns.count) columns")
        footer.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        footer.textColor = .secondaryLabelColor
        footer.lineBreakMode = .byTruncatingTail
        footer.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(container)
        content.addSubview(footer)
        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            container.topAnchor.constraint(equalTo: content.topAnchor),
            container.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -6),
            footer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            footer.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -12),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -7),
        ])
        return content
    }

    private static func errorView(message: String) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let text = scroll.documentView as? NSTextView else { return scroll }
        text.string = "Could not preview this file.\n\n\(message)"
        text.font = .systemFont(ofSize: NSFont.systemFontSize)
        text.textColor = .labelColor
        text.textContainerInset = NSSize(width: 14, height: 14)
        text.isEditable = false
        return scroll
    }
}

/// Quick Look has already loaded a prefix. Its grid must not advertise rows
/// that are only counted in the footer and cannot actually be fetched.
private final class PreviewRows: GridRowSource {
    let columns: [String]
    private let cells: [[Cell]]
    var totalRowCount: Int { cells.count }

    init(_ preview: FilePreview) {
        columns = preview.columns.map(\.name)
        cells = preview.rows.map { $0.map { $0.map(Cell.text) ?? .null } }
    }

    func row(at index: Int) -> [Cell]? {
        cells.indices.contains(index) ? cells[index] : nil
    }

    func rows(at indexes: IndexSet) -> [[Cell]] {
        indexes.compactMap { row(at: $0) }
    }
}
