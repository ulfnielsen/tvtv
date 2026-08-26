import CGtk
import DuckDB
import Foundation
import TVTVCore

// GTK4 front end driven by the real DataGridCoordinator.
//
// Sorting, column layout and paging are NOT reimplemented here -- they are the
// same tested code the macOS app uses. This file is event plumbing plus a
// Cairo/Pango draw routine.
//
// The GtkDrawingArea is deliberately viewport-sized: at 100M rows a
// content-sized widget would be 2e9 px tall and Cairo's coordinate space is
// 24.8 fixed point (~8.4M px). The vertical GtkAdjustment therefore carries a
// ROW INDEX, not a pixel offset -- what NSTableView does internally.

let rowHeight: Double = 20
let headerHeight: Double = 26
let cellPad: Double = 6
let resizeZone: Double = 5

@MainActor
final class App {
    let coordinator: DataGridCoordinator
    var firstRow = 0
    var scrollX: Double = 0
    var area: UnsafeMutablePointer<GtkWidget>?
    var vadj: UnsafeMutablePointer<GtkAdjustment>?
    var hadj: UnsafeMutablePointer<GtkAdjustment>?
    var window: UnsafeMutablePointer<GtkWidget>?
    // Column resize drag
    var resizingColumn: Int?
    var resizeStartWidth: Double = 0
    var drawnRows = 0

    init(coordinator: DataGridCoordinator) { self.coordinator = coordinator }

    var layout: ColumnLayout? { coordinator.headerView?.columnLayout }
    var names: [String] { coordinator.headerView?.columnNames ?? [] }
    var store: RowStore? { coordinator.gridView?.rowStore }
    var sortIndicator: (sourceIndex: Int, ascending: Bool)? {
        coordinator.headerView?.sortIndicator
    }

    func ensure(_ index: Int) {
        guard let store, store.row(at: index) == nil else { return }
        let landed = DispatchSemaphore(value: 0)
        store.onPageLoaded = { _ in landed.signal() }
        store.ensureLoaded(around: index)
        _ = landed.wait(timeout: .now() + 10)
    }

    func visibleRowCount(height: Double) -> Int {
        max(1, Int(((height - headerHeight) / rowHeight).rounded(.down)))
    }

    func scrollBy(rows: Int, height: Double) {
        guard let store else { return }
        let page = visibleRowCount(height: height)
        let maxFirst = max(0, store.totalRowCount - page)
        firstRow = min(max(0, firstRow + rows), maxFirst)
        gtk_adjustment_set_value(vadj, Double(firstRow))
        redraw()
    }

    func redraw() { if let area { gtk_widget_queue_draw(area) } }

    /// Re-syncs the scrollbars after the row count changes (sort/filter).
    func syncAdjustments(height: Double) {
        guard let store, let layout else { return }
        let page = Double(visibleRowCount(height: height))
        gtk_adjustment_set_upper(vadj, Double(store.totalRowCount))
        gtk_adjustment_set_page_size(vadj, page)
        gtk_adjustment_set_page_increment(vadj, page)
        gtk_adjustment_set_upper(hadj, Double(layout.totalContentWidth))
    }
}

@MainActor var app: App!
var mainLoop: OpaquePointer?
var ticks = 0

// MARK: - drawing helpers

func setColor(_ cr: OpaquePointer?, _ r: Double, _ g: Double, _ b: Double) {
    cairo_set_source_rgb(cr, r, g, b)
}

func showText(_ cr: OpaquePointer?, _ layout: OpaquePointer?, _ text: String,
              _ x: Double, _ y: Double, _ maxWidth: Double) {
    guard maxWidth > 2 else { return }
    cairo_save(cr)
    cairo_rectangle(cr, x, y, maxWidth, rowHeight)
    cairo_clip(cr)
    cairo_move_to(cr, x, y + 2)
    pango_layout_set_text(layout, text, -1)
    pango_cairo_show_layout(cr, layout)
    cairo_restore(cr)
}

let drawFunc: @convention(c) (UnsafeMutablePointer<GtkDrawingArea>?, OpaquePointer?,
                              Int32, Int32, gpointer?) -> Void = { _, cr, width, height, _ in
    MainActor.assumeIsolated {
        guard let app, let columns = app.layout else { return }
        let w = Double(width)
        let h = Double(height)
        let dx = -app.scrollX

        setColor(cr, 1, 1, 1)
        cairo_rectangle(cr, 0, 0, w, h)
        cairo_fill(cr)

        let text = pango_cairo_create_layout(cr)
        let font = pango_font_description_from_string("Monospace 10")
        pango_layout_set_font_description(text, font)

        // Only the columns actually on screen, via the tested ColumnLayout.
        let xRange = CGFloat(app.scrollX)...CGFloat(app.scrollX + w)
        let visibleColumns = columns.columns(intersecting: xRange)
        let rowsPerPage = app.visibleRowCount(height: h) + 1
        let first = app.firstRow
        let last = min(first + rowsPerPage, app.store?.totalRowCount ?? 0)
        if last > first { app.ensure(first) }
        app.drawnRows = max(0, last - first)

        var y = headerHeight
        for index in first..<max(first, last) {
            if index % 2 == 1 {
                setColor(cr, 0.97, 0.97, 0.98)
                cairo_rectangle(cr, 0, y, w, rowHeight)
                cairo_fill(cr)
            }
            if let cells = app.store?.row(at: index) {
                for display in visibleColumns {
                    let source = columns.sourceIndex(displayIndex: display)
                    guard source < cells.count else { continue }
                    let cellX = Double(columns.xPosition(displayIndex: display)) + dx
                    let cellW = Double(columns.displayWidths[display])
                    let value: String
                    switch cells[source] {
                    case .null:
                        setColor(cr, 0.62, 0.62, 0.67)
                        value = "NULL"
                    case .text(let t):
                        setColor(cr, 0.1, 0.1, 0.12)
                        value = t
                    }
                    showText(cr, text, value, cellX + cellPad, y, cellW - cellPad * 2)
                }
            }
            y += rowHeight
        }

        // Column separators
        setColor(cr, 0.88, 0.88, 0.90)
        cairo_set_line_width(cr, 1)
        for display in visibleColumns {
            let edge = Double(columns.xPosition(displayIndex: display)
                + columns.displayWidths[display]) + dx
            cairo_move_to(cr, edge - 0.5, 0)
            cairo_line_to(cr, edge - 0.5, h)
        }
        cairo_stroke(cr)

        // Header last, so no row can overdraw it
        setColor(cr, 0.93, 0.93, 0.95)
        cairo_rectangle(cr, 0, 0, w, headerHeight)
        cairo_fill(cr)
        setColor(cr, 0.75, 0.75, 0.78)
        cairo_move_to(cr, 0, headerHeight - 0.5)
        cairo_line_to(cr, w, headerHeight - 0.5)
        cairo_stroke(cr)

        let names = app.names
        let indicator = app.sortIndicator
        for display in visibleColumns {
            let source = columns.sourceIndex(displayIndex: display)
            guard source < names.count else { continue }
            let cellX = Double(columns.xPosition(displayIndex: display)) + dx
            let cellW = Double(columns.displayWidths[display])
            var label = names[source]
            if let indicator, indicator.sourceIndex == source {
                label += indicator.ascending ? "  \u{25B2}" : "  \u{25BC}"
                setColor(cr, 0.05, 0.05, 0.08)
            } else {
                setColor(cr, 0.25, 0.25, 0.3)
            }
            showText(cr, text, label, cellX + cellPad, 3, cellW - cellPad * 2)
        }

        pango_font_description_free(font)
        g_object_unref(UnsafeMutableRawPointer(text))
    }
}

// MARK: - input

/// Header hit-test: returns the display column whose RIGHT edge is within
/// `resizeZone` of x, for resize drags.
@MainActor
func columnEdge(at x: Double) -> Int? {
    guard let columns = app.layout else { return nil }
    let target = CGFloat(x + app.scrollX)
    for display in 0..<columns.columnCount {
        let edge = columns.xPosition(displayIndex: display) + columns.displayWidths[display]
        if abs(Double(edge - target)) <= resizeZone { return display }
    }
    return nil
}

@MainActor
func column(at x: Double) -> Int? {
    guard let columns = app.layout else { return nil }
    let target = CGFloat(x + app.scrollX)
    let hit = columns.columns(intersecting: target...target)
    return hit.first
}

let onPressed: @convention(c) (OpaquePointer?, Int32,
                               Double, Double, gpointer?) -> Void = { gesture, _, x, y, _ in
    MainActor.assumeIsolated {
        guard let app else { return }
        guard y < headerHeight else { return }
        if let edge = columnEdge(at: x) {
            app.resizingColumn = edge
            app.resizeStartWidth = Double(app.layout?.displayWidths[edge] ?? 0)
            return
        }
        // Plain header click -> sort, straight through the coordinator.
        guard let display = column(at: x), let columns = app.layout else { return }
        let source = columns.sourceIndex(displayIndex: display)
        app.coordinator.toggleSort(columnSourceIndex: source)
        app.firstRow = 0
        gtk_adjustment_set_value(app.vadj, 0)
        var height: Int32 = 0
        if let area = app.area { height = gtk_widget_get_height(area) }
        app.syncAdjustments(height: Double(height))
        app.redraw()
    }
}

let onReleased: @convention(c) (OpaquePointer?, Int32,
                                Double, Double, gpointer?) -> Void = { _, _, _, _, _ in
    MainActor.assumeIsolated { app?.resizingColumn = nil }
}

let onDragUpdate: @convention(c) (OpaquePointer?, Double, Double,
                                  gpointer?) -> Void = { _, offsetX, _, _ in
    MainActor.assumeIsolated {
        guard let app, let display = app.resizingColumn, var columns = app.layout else { return }
        let source = columns.sourceIndex(displayIndex: display)
        columns.setWidth(CGFloat(app.resizeStartWidth + offsetX), forColumn: source)
        app.coordinator.headerView?.columnLayout = columns
        app.coordinator.gridView?.columnLayout = columns
        var height: Int32 = 0
        if let area = app.area { height = gtk_widget_get_height(area) }
        app.syncAdjustments(height: Double(height))
        app.redraw()
    }
}

let onScroll: @convention(c) (OpaquePointer?, Double, Double,
                              gpointer?) -> gboolean = { _, _, dy, _ in
    MainActor.assumeIsolated {
        guard let app, let area = app.area else { return 0 }
        app.scrollBy(rows: Int(dy * 3), height: Double(gtk_widget_get_height(area)))
        return 1
    }
}

let onKey: @convention(c) (OpaquePointer?, guint, guint,
                           GdkModifierType, gpointer?) -> gboolean = { _, keyval, _, _, _ in
    MainActor.assumeIsolated {
        guard let app, let area = app.area, let store = app.store else { return 0 }
        let h = Double(gtk_widget_get_height(area))
        let page = app.visibleRowCount(height: h)
        switch keyval {
        case UInt32(GDK_KEY_Down):      app.scrollBy(rows: 1, height: h)
        case UInt32(GDK_KEY_Up):        app.scrollBy(rows: -1, height: h)
        case UInt32(GDK_KEY_Page_Down): app.scrollBy(rows: page, height: h)
        case UInt32(GDK_KEY_Page_Up):   app.scrollBy(rows: -page, height: h)
        case UInt32(GDK_KEY_Home):      app.scrollBy(rows: -store.totalRowCount, height: h)
        case UInt32(GDK_KEY_End):       app.scrollBy(rows: store.totalRowCount, height: h)
        default: return 0
        }
        return 1
    }
}

let onVValue: @convention(c) (UnsafeMutablePointer<GtkAdjustment>?, gpointer?) -> Void = { adj, _ in
    MainActor.assumeIsolated {
        app?.firstRow = Int(gtk_adjustment_get_value(adj))
        app?.redraw()
    }
}

let onHValue: @convention(c) (UnsafeMutablePointer<GtkAdjustment>?, gpointer?) -> Void = { adj, _ in
    MainActor.assumeIsolated {
        app?.scrollX = gtk_adjustment_get_value(adj)
        app?.redraw()
    }
}

// MARK: - setup

func gtkCast<T>(_ widget: UnsafeMutablePointer<GtkWidget>?, to: T.Type) -> UnsafeMutablePointer<T> {
    UnsafeMutableRawPointer(widget!).assumingMemoryBound(to: T.self)
}
func gtkWidget(_ widget: UnsafeMutablePointer<GtkWidget>?) -> UnsafeMutablePointer<GtkWidget> {
    widget!
}
func connect(_ instance: OpaquePointer?, _ signal: String, _ handler: GCallback?) {
    g_signal_connect_data(UnsafeMutableRawPointer(instance!), signal, handler, nil, nil,
                          GConnectFlags(rawValue: 0))
}
func connect(_ instance: UnsafeMutableRawPointer?, _ signal: String, _ handler: GCallback?) {
    g_signal_connect_data(instance, signal, handler, nil, nil, GConnectFlags(rawValue: 0))
}
/// A GtkGesture/GtkEventController is an opaque handle end to end.
func asController(_ handle: OpaquePointer?) -> OpaquePointer { handle! }

let arguments = Array(CommandLine.arguments.dropFirst())
let headless = arguments.contains("--headless")
let filePath = arguments.first { !$0.hasPrefix("--") }
// --sort <col>[:desc] applies a sort at startup (handy for tests/screenshots).
let sortArg: (index: Int, descending: Bool)? = {
    guard let i = arguments.firstIndex(of: "--sort"), i + 1 < arguments.count else { return nil }
    let parts = arguments[i + 1].split(separator: ":")
    guard let column = Int(parts.first ?? "") else { return nil }
    return (column, parts.count > 1 && parts[1].lowercased().hasPrefix("d"))
}()

let db = try Database(store: .inMemory)
let conn = try db.connect()

if let filePath {
    let escaped = filePath.replacingOccurrences(of: "'", with: "''")
    switch URL(fileURLWithPath: filePath).pathExtension.lowercased() {
    case "csv", "tsv":
        try conn.execute("CREATE VIEW data AS SELECT * FROM read_csv('\(escaped)', auto_detect=true)")
    default:
        try conn.execute("CREATE VIEW data AS SELECT * FROM read_parquet('\(escaped)')")
    }
} else {
    try conn.execute("""
        CREATE VIEW data AS
        SELECT i AS id, ('row_' || i) AS label,
               CASE WHEN i % 7 = 0 THEN NULL ELSE ('note_' || (i % 1000)) END AS note,
               (i * 1.5) AS score
        FROM range(100000000) AS t(i)
        """)
}

let schema = try conn.query("SELECT * FROM data LIMIT 0")
let columnInfos: [ColumnInfo] = (0..<Int(schema.columnCount)).map { index in
    ColumnInfo(name: schema.columnName(at: DBInt(index)),
               sourceIndex: index,
               type: ColumnInfo.sqlTypeName(for: schema[DBInt(index)].underlyingDatabaseType))
}

MainActor.assumeIsolated {
    let coordinator = DataGridCoordinator(connection: conn)
    coordinator.switchTo(view: "data", columns: columnInfos)
    app = App(coordinator: coordinator)
    if let sortArg {
        coordinator.toggleSort(columnSourceIndex: sortArg.index)      // -> ASC
        if sortArg.descending { coordinator.toggleSort(columnSourceIndex: sortArg.index) }
    }
    print("rows: \(coordinator.totalRowCount)  columns: \(columnInfos.map(\.name).joined(separator: ", "))")

    gtk_init()

    let window = gtk_window_new()
    app.window = window
    gtk_window_set_title(gtkCast(window, to: GtkWindow.self),
                         "TVTV \u{2014} \(coordinator.totalRowCount) rows")
    gtk_window_set_default_size(gtkCast(window, to: GtkWindow.self), 940, 560)

    let area = gtk_drawing_area_new()
    app.area = area
    gtk_drawing_area_set_draw_func(gtkCast(area, to: GtkDrawingArea.self), drawFunc, nil, nil)
    gtk_widget_set_hexpand(gtkWidget(area), 1)
    gtk_widget_set_vexpand(gtkWidget(area), 1)
    gtk_widget_set_focusable(gtkWidget(area), 1)

    let vadj = gtk_adjustment_new(0, 0, Double(coordinator.totalRowCount), 1, 25, 25)
    let hadj = gtk_adjustment_new(0, 0, Double(app.layout?.totalContentWidth ?? 100), 20, 200, 200)
    app.vadj = vadj
    app.hadj = hadj
    connect(UnsafeMutableRawPointer(vadj), "value-changed", unsafeBitCast(onVValue, to: GCallback.self))
    connect(UnsafeMutableRawPointer(hadj), "value-changed", unsafeBitCast(onHValue, to: GCallback.self))

    let click = gtk_gesture_click_new()
    connect(click, "pressed", unsafeBitCast(onPressed, to: GCallback.self))
    connect(click, "released", unsafeBitCast(onReleased, to: GCallback.self))
    gtk_widget_add_controller(gtkWidget(area), asController(click))

    let drag = gtk_gesture_drag_new()
    connect(drag, "drag-update", unsafeBitCast(onDragUpdate, to: GCallback.self))
    gtk_widget_add_controller(gtkWidget(area), asController(drag))

    let scroll = gtk_event_controller_scroll_new(GTK_EVENT_CONTROLLER_SCROLL_VERTICAL)
    connect(scroll, "scroll", unsafeBitCast(onScroll, to: GCallback.self))
    gtk_widget_add_controller(gtkWidget(area), asController(scroll))

    let keys = gtk_event_controller_key_new()
    connect(keys, "key-pressed", unsafeBitCast(onKey, to: GCallback.self))
    gtk_widget_add_controller(gtkWidget(area), asController(keys))

    let grid = gtk_grid_new()
    let gridPtr = gtkCast(grid, to: GtkGrid.self)
    gtk_grid_attach(gridPtr, gtkWidget(area), 0, 0, 1, 1)
    gtk_grid_attach(gridPtr, gtkWidget(gtk_scrollbar_new(GTK_ORIENTATION_VERTICAL, vadj)), 1, 0, 1, 1)
    gtk_grid_attach(gridPtr, gtkWidget(gtk_scrollbar_new(GTK_ORIENTATION_HORIZONTAL, hadj)), 0, 1, 1, 1)
    gtk_window_set_child(gtkCast(window, to: GtkWindow.self), gtkWidget(grid))
    gtk_window_present(gtkCast(window, to: GtkWindow.self))
}

let loop = g_main_loop_new(nil, 0)
mainLoop = loop

if headless {
    let probe: @convention(c) (gpointer?) -> gboolean = { _ in
        MainActor.assumeIsolated {
            ticks += 1
            guard let app else { return 0 }
            let h = Double(gtk_widget_get_height(app.area))
            switch ticks {
            case 2:
                app.syncAdjustments(height: h)
                app.scrollBy(rows: max(0, (app.store?.totalRowCount ?? 0) - 40), height: h)
                print("scrolled to firstRow=\(app.firstRow), drew \(app.drawnRows) rows")
            case 4:
                // Sort DESC on column 0 through the coordinator.
                app.coordinator.toggleSort(columnSourceIndex: 0)
                app.coordinator.toggleSort(columnSourceIndex: 0)
                app.firstRow = 0
                app.syncAdjustments(height: h)
                app.redraw()
            case 6:
                let indicator = app.sortIndicator
                let top = app.store?.row(at: 0).map { cells in
                    cells.map { c -> String in
                        if case .text(let t) = c { return t } else { return "NULL" }
                    }.joined(separator: " | ")
                } ?? "<none>"
                print("sort indicator: \(indicator.map { "col \($0.sourceIndex) " + ($0.ascending ? "ASC" : "DESC") } ?? "none")")
                print("top row after sort: \(top)")
                g_main_loop_quit(mainLoop)
                return 0
            default: break
            }
            return 1
        }
    }
    g_timeout_add(150, probe, nil)
}

g_main_loop_run(loop)
