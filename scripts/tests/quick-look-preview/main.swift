import AppKit
@testable import TVTVCore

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
    ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { descendants(of: type, in: $0) }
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

    func sharedGrid() -> GridTableView {
        let grids = descendants(of: GridTableView.self, in: root)
        check(grids.count == 1, "Finder must use the same GridTableView as the app")
        return grids[0]
    }

    func tableView() -> NSTableView {
        let tables = descendants(of: NSTableView.self, in: sharedGrid())
        check(tables.count == 1, "Expected a native NSTableView in the preview")
        return tables[0]
    }

    load("wide.csv")
    let grid = sharedGrid()
    let table = tableView()
    guard let header = descendants(of: GridTableHeaderView.self, in: root).first,
          let scroll = table.enclosingScrollView else {
        preconditionFailure("Expected shared grid header and scroll view")
    }
    check(table.numberOfRows == 200 && grid.columnLayout.columnCount == 9, "Cap or fixture columns were lost")
    check(header.window === window && scroll.hasVerticalScroller && scroll.hasHorizontalScroller,
          "Shared header or scroll axes are missing")
    check(!grid.editingEnabled && !header.allowsColumnInteraction, "Preview exposed app-only controls")
    check(descendants(of: MinimapOverlayView.self, in: grid).isEmpty, "Preview must not install the app's minimap")
    let defaultGrid = GridTableView(rowStore: EmptyRows(), columnLayout: grid.columnLayout)
    check(descendants(of: MinimapOverlayView.self, in: defaultGrid).count == 1,
          "The main grid must still install its minimap by default")
    check(GridTableHeaderView(columnLayout: grid.columnLayout).allowsColumnInteraction,
          "The app's default header must remain interactive")
    var headerActions = 0
    header.onColumnTapped = { _ in headerActions += 1 }
    header.onColumnFilterRequested = { _, _ in headerActions += 1 }
    for (eventType, offsetX) in [(NSEvent.EventType.leftMouseDown, 10), (.rightMouseDown, 45)] {
        let event = NSEvent.mouseEvent(with: eventType, location: header.convert(NSPoint(x: offsetX, y: 12), to: nil),
                                       modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                       context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        if eventType == .leftMouseDown { header.mouseDown(with: event) } else { header.rightMouseDown(with: event) }
    }
    check(headerActions == 0, "Preview header fired a sort or filter action")
    grid.selectRows(IndexSet(integer: 0))
    check(grid.copyText(includeHeader: true)?.hasPrefix("row\tname\tcolumn_0") == true,
          "Shared grid did not receive the source columns")
    check(grid.copyText(includeHeader: false)?.hasPrefix("0\t\t<&>") == true,
          "Shared grid did not receive literal values and blank NULLs")

    let initialHeaderY = header.convert(.zero, to: nil).y
    let clip = scroll.contentView
    table.scrollRowToVisible(90)
    check(clip.bounds.minY > 0, "Rows did not scroll vertically")
    check(header.convert(.zero, to: nil).y == initialHeaderY, "Header moved vertically with the rows")
    let initialX = clip.bounds.minX
    grid.scrollToColumn(grid.columnLayout.columnCount - 1)
    waitFor("Header did not scroll horizontally in sync with the rows") {
        clip.bounds.minX > initialX && abs(header.bounds.minX - clip.bounds.minX) < 1
    }
    check(descendants(of: NSTextField.self, in: root).filter { $0.enclosingScrollView == nil }
        .map(\.stringValue) == ["Showing 200 of 250 rows · 9 columns"], "Missing footer or unexpected title bar")
    check(header.frame.height == 28, "Unlabeled preview must keep its single-line header")
    print("PASS: native read-only table, bounded cells, fixed vertical header and aligned horizontal scroll")

    load("labeled.parquet")
    guard let labeled = descendants(of: GridTableHeaderView.self, in: root).first else {
        preconditionFailure("Missing Parquet preview header")
    }
    check((0..<3).map { labeled.columnLabel(atDisplayIndex: $0) } == ["Subject Identifier", nil, "Âge à la visite"],
          "Expected Parquet labels under their corresponding column names")
    check(labeled.frame.height == 38, "Labeled preview header must have room for a second line")
    print("PASS: Parquet labels in the shared preview header")

    load("empty.duckdb")
    let empty = tableView()
    check(empty.numberOfRows == 0 && sharedGrid().columnLayout.columnCount == 1
        && descendants(of: GridTableHeaderView.self, in: root).first?.window === window,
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
    sharedGrid().selectRows(IndexSet(integer: 0))
    check(sharedGrid().copyText(includeHeader: true) == "latest\nread me", "Newest result not installed")
    FilePreview.releaseSlowRead.signal()
    waitFor("Superseded request did not complete") { completions["slow.parquet"] == 1 }
    check(sharedGrid().copyText(includeHeader: true) == "latest\nread me", "Late result replaced the newest one")
    var discarded: PreviewViewController? = PreviewViewController()
    let wasReleased = { [weak discarded] in discarded == nil }
    request("discarded.tsv", on: discarded)
    discarded = nil
    check(wasReleased(), "A pending read must not retain its preview controller")
    waitFor("Released controller's request did not complete") { completions["discarded.tsv"] == 1 }
    check(completions.count == 7 && completions.values.allSatisfy { $0 == 1 }, "Expected one completion per request")
    print("PASS: main-thread completion, stale result suppression, completion after controller release")
}

private final class EmptyRows: GridRowSource {
    let columns: [String] = []
    let totalRowCount = 0
    func row(at index: Int) -> [Cell]? { nil }
    func rows(at indexes: IndexSet) -> [[Cell]] { [] }
}

MainActor.assumeIsolated { testQuickLookPreview() }
