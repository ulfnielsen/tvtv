import CGtk
import DuckDB
import Foundation
import TVTVCore

// GTK4 spike: the virtualized, custom-drawn grid, over the real RowStore.
//
// This is the piece with no Linux equivalent -- GridTableView/RowContentView
// custom-draw into a recycled NSTableView. The equivalent here is a fixed-size
// GtkDrawingArea plus an explicit GtkAdjustment, NOT a widget sized to the full
// content height: at 100M rows a full-height widget would be 2e9 px tall and
// Cairo's coordinate space is 24.8 fixed point (~8.4M px). So scroll position
// is mapped to a first-row index and only the visible rows are ever drawn --
// the same thing NSTableView does internally.

let rowHeight: Double = 20
let headerHeight: Double = 26
let gutter: Double = 8

final class Grid {
    let store: RowStore
    let columns: [String]
    var widths: [Double]
    var firstRow: Int = 0
    var adjustment: UnsafeMutablePointer<GtkAdjustment>?
    var drawnRows = 0
    var maxRowsDrawn = 0

    init(store: RowStore, columns: [String]) {
        self.store = store
        self.columns = columns
        // Cheap initial sizing, mirroring ColumnLayout.defaultWidth.
        self.widths = columns.map { max(90, Double($0.count) * 9 + 40) }
    }

    /// Blocks only on a cache miss; a loaded page returns immediately.
    func ensure(_ index: Int) {
        guard store.row(at: index) == nil else { return }
        let landed = DispatchSemaphore(value: 0)
        store.onPageLoaded = { _ in landed.signal() }
        store.ensureLoaded(around: index)
        _ = landed.wait(timeout: .now() + 10)
    }
}

var grid: Grid!
var ticks = 0
var mainLoop: OpaquePointer?

// MARK: - drawing

func setColor(_ cr: OpaquePointer?, _ r: Double, _ g: Double, _ b: Double) {
    cairo_set_source_rgb(cr, r, g, b)
}

func drawText(_ cr: OpaquePointer?, _ layout: OpaquePointer?, _ text: String,
              _ x: Double, _ y: Double, _ maxWidth: Double) {
    cairo_save(cr)
    cairo_rectangle(cr, x, y, maxWidth, rowHeight)
    cairo_clip(cr)
    cairo_move_to(cr, x, y + 3)
    pango_layout_set_text(layout, text, -1)
    pango_cairo_show_layout(cr, layout)
    cairo_restore(cr)
}

let drawFunc: @convention(c) (UnsafeMutablePointer<GtkDrawingArea>?, OpaquePointer?,
                              Int32, Int32, gpointer?) -> Void = { _, cr, width, height, _ in
    guard let grid else { return }
    let w = Double(width)
    let h = Double(height)

    // Background
    setColor(cr, 1, 1, 1)
    cairo_rectangle(cr, 0, 0, w, h)
    cairo_fill(cr)

    let layout = pango_cairo_create_layout(cr)
    let font = pango_font_description_from_string("Monospace 10")
    pango_layout_set_font_description(layout, font)

    // How many rows fit; this is the ONLY number of rows we touch.
    let visible = Int(((h - headerHeight) / rowHeight).rounded(.up))
    let first = grid.firstRow
    let last = min(first + visible, grid.store.totalRowCount)
    if last > first { grid.ensure(first) }
    grid.drawnRows = max(0, last - first)
    grid.maxRowsDrawn = max(grid.maxRowsDrawn, grid.drawnRows)

    // Rows (zebra striping + cells)
    var y = headerHeight
    for index in first..<max(first, last) {
        if index % 2 == 1 {
            setColor(cr, 0.97, 0.97, 0.98)
            cairo_rectangle(cr, 0, y, w, rowHeight)
            cairo_fill(cr)
        }
        if let cells = grid.store.row(at: index) {
            var x = gutter
            for (c, cell) in cells.enumerated() where c < grid.widths.count {
                let text: String
                switch cell {
                case .null:
                    setColor(cr, 0.6, 0.6, 0.65)
                    text = "NULL"
                case .text(let t):
                    setColor(cr, 0.1, 0.1, 0.12)
                    text = t
                }
                drawText(cr, layout, text, x, y, grid.widths[c] - gutter)
                x += grid.widths[c]
            }
        }
        y += rowHeight
    }

    // Column separators
    setColor(cr, 0.88, 0.88, 0.90)
    cairo_set_line_width(cr, 1)
    var x = 0.0
    for width in grid.widths {
        x += width
        cairo_move_to(cr, x - 0.5, 0)
        cairo_line_to(cr, x - 0.5, h)
    }
    cairo_stroke(cr)

    // Header, painted last so it is never overdrawn by a row
    setColor(cr, 0.93, 0.93, 0.95)
    cairo_rectangle(cr, 0, 0, w, headerHeight)
    cairo_fill(cr)
    setColor(cr, 0.75, 0.75, 0.78)
    cairo_move_to(cr, 0, headerHeight - 0.5)
    cairo_line_to(cr, w, headerHeight - 0.5)
    cairo_stroke(cr)
    setColor(cr, 0.15, 0.15, 0.2)
    var hx = gutter
    for (i, name) in grid.columns.enumerated() where i < grid.widths.count {
        drawText(cr, layout, name, hx, 4, grid.widths[i] - gutter)
        hx += grid.widths[i]
    }

    pango_font_description_free(font)
    g_object_unref(UnsafeMutableRawPointer(layout))
}

// MARK: - setup

let args = Array(CommandLine.arguments.dropFirst())
let path = args.first
let headless = args.contains("--headless")

let db = try Database(store: .inMemory)
let conn = try db.connect()

if let path, !path.hasPrefix("--") {
    let escaped = path.replacingOccurrences(of: "'", with: "''")
    let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
    switch ext {
    case "csv", "tsv":
        try conn.execute("CREATE VIEW data AS SELECT * FROM read_csv('\(escaped)', auto_detect=true)")
    default:
        try conn.execute("CREATE VIEW data AS SELECT * FROM read_parquet('\(escaped)')")
    }
} else {
    // No file given: synthesize enough rows to prove the widget never scales
    // with row count.
    try conn.execute("""
        CREATE VIEW data AS
        SELECT i AS id, ('row_' || i) AS label,
               CASE WHEN i % 7 = 0 THEN NULL ELSE ('note_' || (i % 1000)) END AS note,
               (i * 1.5) AS score
        FROM range(100000000) AS t(i)
        """)
}

let schema = try conn.query("SELECT * FROM data LIMIT 0")
let columns = (0..<Int(schema.columnCount)).map { schema.columnName(at: DBInt($0)) }
let store = RowStore(connection: conn, view: "data", pageSize: 10_000)
grid = Grid(store: store, columns: columns)
print("rows: \(store.totalRowCount)  columns: \(columns.joined(separator: ", "))")

/// GTK's C API hands back `GtkWidget *`; these are the two casts needed to
/// talk to the concrete subclasses.
func gtkCast<T>(_ widget: UnsafeMutablePointer<GtkWidget>?, to: T.Type) -> UnsafeMutablePointer<T> {
    UnsafeMutableRawPointer(widget!).assumingMemoryBound(to: T.self)
}
func gtkWidget(_ widget: UnsafeMutablePointer<GtkWidget>?) -> UnsafeMutablePointer<GtkWidget> {
    widget!
}

gtk_init()

let window = gtk_window_new()
gtk_window_set_title(gtkCast(window, to: GtkWindow.self), "TVTV \u{2014} \(store.totalRowCount) rows")
gtk_window_set_default_size(gtkCast(window, to: GtkWindow.self), 900, 520)

let area = gtk_drawing_area_new()
gtk_drawing_area_set_draw_func(gtkCast(area, to: GtkDrawingArea.self), drawFunc, nil, nil)
gtk_widget_set_hexpand(gtkWidget(area), 1)
gtk_widget_set_vexpand(gtkWidget(area), 1)

// Explicit adjustment: upper is the ROW COUNT, not a pixel height.
let adj = gtk_adjustment_new(0, 0, Double(store.totalRowCount), 1, 25, 25)
grid.adjustment = adj
let scrollbar = gtk_scrollbar_new(GTK_ORIENTATION_VERTICAL, adj)

let valueChanged: @convention(c) (UnsafeMutablePointer<GtkAdjustment>?, gpointer?) -> Void = { a, data in
    grid.firstRow = Int(gtk_adjustment_get_value(a))
    if let data { gtk_widget_queue_draw(data.assumingMemoryBound(to: GtkWidget.self)) }
}
g_signal_connect_data(adj, "value-changed",
                      unsafeBitCast(valueChanged, to: GCallback.self),
                      UnsafeMutableRawPointer(gtkWidget(area)), nil, GConnectFlags(rawValue: 0))

let box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0)
gtk_box_append(gtkCast(box, to: GtkBox.self), gtkWidget(area))
gtk_box_append(gtkCast(box, to: GtkBox.self), gtkWidget(scrollbar))
gtk_window_set_child(gtkCast(window, to: GtkWindow.self), gtkWidget(box))
gtk_window_present(gtkCast(window, to: GtkWindow.self))

let loop = g_main_loop_new(nil, 0)
mainLoop = loop

if headless {
    // Pump the loop, jump deep into the file, and report -- so the spike can be
    // verified without a human at the display.
    let probe: @convention(c) (gpointer?) -> gboolean = { _ in
        ticks += 1
        if ticks == 3 {
            let deep = Double(max(0, grid.store.totalRowCount - 40))
            gtk_adjustment_set_value(grid.adjustment, deep)
        }
        if ticks >= 6 {
            print("drew \(grid.drawnRows) rows this frame "
                  + "(max \(grid.maxRowsDrawn)) at firstRow=\(grid.firstRow)")
            g_main_loop_quit(mainLoop)
            return 0
        }
        return 1
    }
    g_timeout_add(120, probe, nil)
}

g_main_loop_run(loop)
