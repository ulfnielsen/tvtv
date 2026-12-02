import AppKit
import TVTVCore

@MainActor func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
        exit(EXIT_FAILURE)
    }
}

@MainActor func waitFor(_ message: String, _ ready: () -> Bool) {
    let deadline = Date().addingTimeInterval(5)
    while !ready() && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    check(ready(), message)
}

@MainActor func descendants<T: NSView>(of type: T.Type, in view: NSView) -> [T] {
    (view as? T).map { [$0] } ?? view.subviews.flatMap { descendants(of: type, in: $0) }
}

@MainActor func testQuickLookPreview() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let controller = PreviewViewController()
    let root = controller.view
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 330),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = root
    var completions: [String: Int] = [:]

    func request(_ name: String, on target: PreviewViewController? = nil) {
        (target ?? controller).preparePreviewOfFile(at: URL(fileURLWithPath: "/fixtures/\(name)")) { error in
            check(Thread.isMainThread && error == nil, "\(name) must complete on main with a rendered preview")
            completions[name, default: 0] += 1
        }
    }

    func load(_ name: String) {
        request(name)
        waitFor("\(name) did not complete") { completions[name] == 1 }
        root.layoutSubtreeIfNeeded()
    }

    func tableView() -> NSTableView {
        let tables = descendants(of: NSTableView.self, in: root)
        check(tables.count == 1, "Expected a native NSTableView in the preview")
        return tables[0]
    }

    load("wide.csv")
    let table = tableView()
    guard let header = table.headerView, let scroll = table.enclosingScrollView else {
        preconditionFailure("Expected native header and scroll view")
    }
    check(table.numberOfRows == 200 && table.numberOfColumns == 9, "Cap or fixture columns were lost")
    check(header.window === window && scroll.hasVerticalScroller && scroll.hasHorizontalScroller,
          "Native header or scroll axes are missing")
    check(table.tableColumns[0].title.contains("row") && table.tableColumns[0].title.contains("BIGINT"),
          "Header must show name and type")
    check(table.tableColumns.allSatisfy { $0.width < root.bounds.width }, "Wide headers must not expand past the viewport")
    check(table.tableColumns.last?.headerCell.lineBreakMode == .byTruncatingMiddle
        && table.tableColumns.last?.headerToolTip?.hasSuffix("VARCHAR") == true,
        "A truncated header must keep its full name and type available")
    let firstCell = table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTextField
    let nullCell = table.view(atColumn: 1, row: 0, makeIfNecessary: true) as? NSTextField
    let longCell = table.view(atColumn: 2, row: 0, makeIfNecessary: true) as? NSTextField
    check(firstCell?.stringValue == "0" && firstCell?.isEditable == false && nullCell?.stringValue == "",
          "Values and NULL must be displayed read-only")
    check(longCell?.stringValue.hasPrefix("<&>") == true && longCell?.lineBreakMode == .byTruncatingTail,
          "Long values must remain literal text and truncate within their cells")

    let initialHeaderY = header.convert(.zero, to: nil).y
    let clip = scroll.contentView
    table.scrollRowToVisible(90)
    check(clip.bounds.minY > 0, "Rows did not scroll vertically")
    check(header.convert(.zero, to: nil).y == initialHeaderY, "Header moved vertically with the rows")
    let initialX = clip.bounds.minX
    table.scrollColumnToVisible(table.numberOfColumns - 1)
    waitFor("Header did not scroll horizontally in sync with the rows") {
        clip.bounds.minX > initialX && abs(header.convert(.zero, to: nil).x - table.convert(.zero, to: nil).x) < 1
    }
    check(descendants(of: NSTextField.self, in: root).filter { $0.enclosingScrollView == nil }
        .map(\.stringValue) == ["Showing 200 of 250 rows · 9 columns"], "Missing footer or unexpected title bar")
    print("PASS: native read-only table, bounded cells, fixed vertical header and aligned horizontal scroll")

    load("empty.duckdb")
    let empty = tableView()
    check(empty.numberOfRows == 0 && empty.numberOfColumns == 1 && empty.headerView?.window === window,
          "An empty result must keep its schema header")
    check(descendants(of: NSTextField.self, in: root).contains { $0.stringValue == "0 rows · 1 columns" },
          "Empty result is missing its count")

    load("bad.tsv")
    check(descendants(of: NSTableView.self, in: root).isEmpty, "Error retained the previous result")
    let error = descendants(of: NSTextView.self, in: root).first
    check(error?.string.contains("Invalid <header> & inconsistent columns.\nCheck the source file.") == true
        && error?.isEditable == false, "Error must be readable plain text")
    print("PASS: empty schema and count, readable native error")

    request("slow.parquet")
    check(root.subviews.isEmpty, "A new request must clear the previous preview while loading")
    load("latest.vtx")
    check(tableView().tableColumns[0].title.contains("latest"), "Newest result not installed")
    FilePreview.releaseSlowRead.signal()
    waitFor("Superseded request did not complete") { completions["slow.parquet"] == 1 }
    check(tableView().tableColumns[0].title.contains("latest"), "Late result replaced the newest one")
    var discarded: PreviewViewController? = PreviewViewController()
    let wasReleased = { [weak discarded] in discarded == nil }
    request("discarded.tsv", on: discarded)
    discarded = nil
    check(wasReleased(), "A pending read must not retain its preview controller")
    waitFor("Released controller's request did not complete") { completions["discarded.tsv"] == 1 }
    check(completions.count == 6 && completions.values.allSatisfy { $0 == 1 }, "Expected one completion per request")
    print("PASS: main-thread completion, stale result suppression, completion after controller release")
}

MainActor.assumeIsolated { testQuickLookPreview() }
