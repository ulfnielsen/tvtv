import Cocoa
import Quartz
import TVTVCore

/// A read-only Quick Look preview using the same file readers as the app.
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
                        self.present(PreviewTableView(preview: preview))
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

private final class PreviewTableView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let rows: [[String?]]

    init(preview: FilePreview) {
        rows = preview.rows
        super.init(frame: .zero)

        let table = NSTableView()
        table.headerView = NSTableHeaderView(frame: NSRect(x: 0, y: 0, width: 1, height: 28))
        table.rowHeight = 23
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsColumnReordering = false
        table.dataSource = self
        table.delegate = self
        for (index, field) in preview.columns.enumerated() {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(index)))
            let title = "\(field.name)  ·  \(field.type)"
            column.title = title
            column.headerToolTip = title
            column.headerCell.lineBreakMode = .byTruncatingMiddle
            column.minWidth = 80
            column.maxWidth = 360
            let font = column.headerCell.font ?? NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
            let textWidth = String(title.prefix(120)).size(withAttributes: [.font: font]).width
            column.width = min(column.maxWidth, max(140, ceil(textWidth) + 24))
            table.addTableColumn(column)
        }

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)

        let count = preview.truncated ? "Showing \(rows.count) of \(preview.totalRowCount)" : "\(preview.totalRowCount)"
        let footer = NSTextField(labelWithString: "\(count) rows · \(preview.columns.count) columns")
        footer.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        footer.textColor = .secondaryLabelColor
        footer.lineBreakMode = .byTruncatingTail
        footer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(footer)

        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -6),
            footer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            footer.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            footer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("PreviewTableView is created programmatically") }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let index = Int(tableColumn.identifier.rawValue) else { return nil }
        let cell = (tableView.makeView(withIdentifier: tableColumn.identifier, owner: self) as? NSTextField)
            ?? NSTextField(labelWithString: "")
        cell.identifier = tableColumn.identifier
        cell.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        cell.lineBreakMode = .byTruncatingTail
        cell.stringValue = rows[row][index] ?? ""
        return cell
    }
}
