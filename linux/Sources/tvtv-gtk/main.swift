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

// Geometry mirrors the AppKit grid: NSTableView rowHeight 20 with a 2pt
// intercell gap, so the row PITCH is 22 and content occupies the top 20.
let rowHeight: Double = 20
let rowPitch: Double = Double(GridTableView.rowHeight + GridTableView.intercellSpacingHeight)
let headerHeight: Double = 28
let cellPad: Double = 4              // RowContentView's textRect inset
let resizeZone: Double = Double(GridTableHeaderView.resizeHitZone)
// Header gutter: [sort glyph][filter glyph] then a gap, then the label.
let gutter: Double = Double(GridTableHeaderView.leadingGutterWidth)
let sortZone: Double = Double(GridTableHeaderView.sortGlyphZoneWidth)
let filterZone: Double = Double(GridTableHeaderView.filterGlyphZoneWidth)
let labelGap: Double = Double(GridTableHeaderView.labelLeadingGap)

// Palette approximating the macOS semantic colours the AppKit views use.
let cLabel      = (0.10, 0.10, 0.12)
let cSecondary  = (0.45, 0.45, 0.50)
let cAccent     = (0.21, 0.45, 0.85)
let cGridLine   = (0.85, 0.85, 0.87)
let cHeaderBg   = (0.96, 0.96, 0.97)
let cSeparator  = (0.78, 0.78, 0.81)
let cBanding    = (0.975, 0.975, 0.98)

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
    // Header press state: a press becomes a sort on release, or a reorder if
    // it travels past GridTableHeaderView.dragThreshold first.
    var pressedColumn: Int?
    var didDragColumn = false
    var minimapFrame: CGRect = .zero
    // Live viewport size, from the drawing area's "resize" signal. The
    // adjustments are meaningless until these are real.
    var viewportWidth: Double = 0
    var viewportHeight: Double = 0
    var vScrollbar: UnsafeMutablePointer<GtkWidget>?
    var hScrollbar: UnsafeMutablePointer<GtkWidget>?
    var saveButton: UnsafeMutablePointer<GtkWidget>?
    var editButton: UnsafeMutablePointer<GtkWidget>?
    // Inline cell editor
    var editPopover: UnsafeMutablePointer<GtkWidget>?
    var editEntry: UnsafeMutablePointer<GtkWidget>?
    var editingCell: (row: Int, displayColumn: Int)?
    var fileURL: URL?
    var sqlEntry: UnsafeMutablePointer<GtkWidget>?
    var completionPopover: UnsafeMutablePointer<GtkWidget>?
    var completionSuggestions: [String] = []
    var sourceView: String = "data"
    /// The view currently on screen: the file's own view, or the SQL result.
    var currentViewName: String = "data"
    var sourceColumns: [ColumnInfo] = []
    var drawnRows = 0
    var searchEntry: UnsafeMutablePointer<GtkWidget>?
    var statusLabel: UnsafeMutablePointer<GtkWidget>?
    // Quick-filter popover state
    var filterPopover: UnsafeMutablePointer<GtkWidget>?
    var filterColumnName: String?
    var filterChecks: [(value: String, button: UnsafeMutablePointer<GtkWidget>?)] = []

    let connection: Connection

    init(coordinator: DataGridCoordinator, connection: Connection) {
        self.coordinator = coordinator
        self.connection = connection
    }

    var layout: ColumnLayout? { coordinator.headerView?.columnLayout }
    var names: [String] { coordinator.headerView?.columnNames ?? [] }
    var store: RowStore? { coordinator.gridView?.rowStore }
    var sortIndicator: (sourceIndex: Int, ascending: Bool)? {
        coordinator.headerView?.sortIndicator
    }

    /// Rows the coordinator was last told about, so the range is published on
    /// change rather than every frame (GridTableView.reportVisibleRows does the
    /// same).
    var lastReportedRange: ClosedRange<Int>?
    /// The visible range the last draw wanted, and how long it has held still.
    var pendingRange: Range<Int>?
    var settledRange: Range<Int>?
    var stableTicks = 0
    var showingResizeCursor = false

    /// Make sure EVERY page the viewport spans is requested, not just the one
    /// holding the first row. A viewport straddling a page boundary otherwise
    /// renders the tail of the loaded page and then blank rows.
    func ensureVisible(first: Int, last: Int) {
        guard let store, last > first else { return }
        let pageSize = DataGridCoordinator.pageSize
        var row = first
        while row < last {
            ensure(row)
            row = ((row / pageSize) + 1) * pageSize      // next page boundary
        }
        _ = store
    }

    /// Called on a timer: once the visible range has held still briefly,
    /// request its pages and publish it. Scrolling past a position no longer
    /// costs a page load, so the settled page is first in the queue rather
    /// than last.
    func settleTick() {
        guard let range = pendingRange, !range.isEmpty else { return }
        if range == settledRange { return }          // already requested
        guard range == lastSeenRange else {           // still moving
            lastSeenRange = range
            stableTicks = 0
            return
        }
        stableTicks += 1
        guard stableTicks >= 3 else { return }        // ~150ms at a 50ms tick
        settledRange = range
        ensureVisible(first: range.lowerBound, last: range.upperBound)
        reportVisibleRows(first: range.lowerBound, last: range.upperBound - 1)
    }
    var lastSeenRange: Range<Int>?

    /// Hand the visible range to the coordinator, which drives prefetch and the
    /// debounced visible-rows publish. Without this its prefetch never runs and
    /// visibleFirstRow/visibleLastRow stay stale.
    func reportVisibleRows(first: Int, last: Int) {
        guard last >= first else { return }
        let range = first...last
        guard range != lastReportedRange else { return }
        lastReportedRange = range
        coordinator.gridView?.onVisibleRowsChanged?(first, last)
    }

    /// Non-blocking: request the page and draw what is already there. The
    /// coordinator owns `onPageLoaded` -- overwriting it would break its own
    /// applyPageLoaded/recomputeMatches path -- and repaints us via
    /// `reloadVisible` when the page lands.
    func ensure(_ index: Int) {
        guard let store, store.row(at: index) == nil else { return }
        store.ensureLoaded(around: index)
    }

    /// Re-attaches the repaint hook; the coordinator builds a NEW GridTableView
    /// on every sort/filter, so this must run after each rebuild.
    func attachHooks() {
        coordinator.gridView?.onReloadVisible = { [weak self] in
            guard let self else { return }
            self.updateStatus()
            self.redraw()
        }
    }

    func visibleRowCount(height: Double) -> Int {
        max(1, Int(((height - headerHeight) / rowPitch).rounded(.down)))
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

    /// A filter can shrink the row count beneath the current scroll position,
    /// so clamp before drawing rather than paging past the end.
    func clampFirstRow(height: Double) {
        guard let store else { return }
        let maxFirst = max(0, store.totalRowCount - visibleRowCount(height: height))
        if firstRow > maxFirst {
            firstRow = maxFirst
            gtk_adjustment_set_value(vadj, Double(firstRow))
        }
    }

    /// Scrolls so `row` sits inside the viewport, centring it when it is not.
    func scrollTo(row: Int, height: Double) {
        let page = visibleRowCount(height: height)
        guard row < firstRow || row >= firstRow + page else { return }
        guard let store else { return }
        let maxFirst = max(0, store.totalRowCount - page)
        firstRow = min(max(0, row - page / 2), maxFirst)
        gtk_adjustment_set_value(vadj, Double(firstRow))
    }

    /// Title carries the dirty marker, as the macOS window does.
    func updateTitle() {
        guard let window else { return }
        guard let name = fileURL?.lastPathComponent ?? (store == nil ? nil : "synthetic") else {
            gtk_window_set_title(gtkCast(window, to: GtkWindow.self), "TVTV")
            return
        }
        let rows = store?.totalRowCount ?? 0
        let dirty = coordinator.isDirty ? " \u{2022} edited" : ""
        gtk_window_set_title(gtkCast(window, to: GtkWindow.self),
                             "TVTV \u{2014} \(name) \u{2014} \(rows) rows\(dirty)")
    }

    /// COPY the edit table over a path, mirroring AppModel.writeEdits.
    func writeEdits(toPath path: String) -> String? {
        guard let options = App.copyOptions(forExtension:
                URL(fileURLWithPath: path).pathExtension.lowercased()) else {
            return "saving to .\(URL(fileURLWithPath: path).pathExtension) isn't supported "
                 + "(parquet, csv, tsv)"
        }
        let escaped = path.replacingOccurrences(of: "'", with: "''")
        do {
            try connection.execute(
                "COPY (SELECT * FROM \"\(DataGridCoordinator.editView)\") TO '\(escaped)' \(options)")
            coordinator.markSaved()
            updateTitle()
            return nil
        } catch {
            return "save failed: \(error)"
        }
    }

    static func copyOptions(forExtension ext: String) -> String? {
        switch ext {
        case "parquet": return "(FORMAT PARQUET)"
        case "csv": return "(FORMAT CSV, HEADER)"
        case "tsv": return "(FORMAT CSV, HEADER, DELIMITER '\t')"
        default: return nil
        }
    }

    func updateStatus() {
        guard let statusLabel else { return }
        let text: String
        if coordinator.searchTermLower.isEmpty {
            text = ""
        } else if coordinator.matchCount == 0 {
            text = "no matches in loaded rows"
        } else if let position = coordinator.currentMatchPosition {
            text = "\(position) of \(coordinator.matchCount)"
        } else {
            text = "\(coordinator.matchCount) matches"
        }
        gtk_label_set_text(OpaquePointer(statusLabel), text)
    }

    /// Re-syncs the scrollbars after the row count changes (sort/filter).
    /// Both adjustments describe the CURRENT viewport. page_size is what sizes
    /// the scrollbar thumb and caps its travel (GTK clamps value to
    /// upper - page_size), so a stale page_size lets the user scroll past the
    /// end vertically and past the content horizontally.
    func syncAdjustments() {
        guard let store, let layout, viewportHeight > 0 else {
            // No file open: there is nothing to scroll in either direction.
            setVisible(vScrollbar, false)
            setVisible(hScrollbar, false)
            return
        }
        let rows = Double(visibleRowCount(height: viewportHeight))
        gtk_adjustment_set_upper(vadj, Double(store.totalRowCount))
        gtk_adjustment_set_page_size(vadj, rows)
        gtk_adjustment_set_page_increment(vadj, max(1, rows - 1))
        gtk_adjustment_set_step_increment(vadj, 1)

        gtk_adjustment_set_upper(hadj, Double(layout.totalContentWidth))
        gtk_adjustment_set_page_size(hadj, viewportWidth)
        gtk_adjustment_set_page_increment(hadj, max(1, viewportWidth - 20))
        gtk_adjustment_set_step_increment(hadj, 20)

        clampFirstRow(height: viewportHeight)

        // GTK keeps an unscrollable scrollbar visible with its thumb filling
        // the trough. Hide it instead -- an inert scrollbar reads as a bug.
        //
        // Only write when the value actually CHANGES: toggling visibility
        // re-allocates the drawing area, which re-emits "resize" and calls
        // straight back in here. Writing unconditionally is an infinite layout
        // loop that starves the main loop and the window never maps.
        setVisible(vScrollbar, Double(store.totalRowCount) > rows)
        setVisible(hScrollbar, Double(layout.totalContentWidth) > viewportWidth)
    }

    private func setVisible(_ widget: UnsafeMutablePointer<GtkWidget>?, _ wanted: Bool) {
        guard let widget else { return }
        let current = gtk_widget_get_visible(widget) != 0
        guard current != wanted else { return }
        gtk_widget_set_visible(widget, wanted ? 1 : 0)
    }

    /// Toolbar state that depends on whether we are editing.
    func updateToolbar() {
        if let button = saveButton {
            gtk_widget_set_visible(gtkWidget(button), coordinator.isEditing ? 1 : 0)
        }
        if let button = editButton {
            gtk_button_set_label(gtkCast(button, to: GtkButton.self),
                                 coordinator.isEditing ? "Stop editing" : "Edit")
        }
    }
}

@MainActor var app: App!
var ticks = 0
var elapsed = 0
var step = 0
var seed = 12345

// MARK: - drawing helpers

func setColor(_ cr: OpaquePointer?, _ r: Double, _ g: Double, _ b: Double) {
    cairo_set_source_rgb(cr, r, g, b)
}

/// Pango's units are 1/1024 px.
let pangoScale: Double = 1024

/// Draws one clipped, end-ellipsized run of text -- AppKit truncates the same
/// way via `.truncatesLastVisibleLine`, so a too-narrow column reads as
/// "score (DECI…" rather than a hard cut.
func showText(_ cr: OpaquePointer?, _ layout: OpaquePointer?, _ text: String,
              _ x: Double, _ y: Double, _ maxWidth: Double) {
    guard maxWidth > 2 else { return }
    cairo_save(cr)
    cairo_rectangle(cr, x, y, maxWidth, rowHeight)
    cairo_clip(cr)
    cairo_move_to(cr, x, y + 2)
    pango_layout_set_text(layout, text, -1)
    pango_layout_set_width(layout, Int32(maxWidth * pangoScale))
    pango_layout_set_ellipsize(layout, PANGO_ELLIPSIZE_END)
    pango_cairo_show_layout(cr, layout)
    // Measuring callers (the header's type suffix) need the natural width.
    pango_layout_set_width(layout, -1)
    pango_layout_set_ellipsize(layout, PANGO_ELLIPSIZE_NONE)
    cairo_restore(cr)
}

/// Sort pictograph: a neutral three-line "≡" when this column is not the sort
/// column, or a filled triangle in the accent colour pointing the sort way.
/// Same shape language as GridTableHeaderView.drawSortGlyph.
func drawSortGlyph(_ cr: OpaquePointer?, _ rect: CGRect, ascending: Bool?) {
    guard rect.width > 0, rect.height > 0 else { return }
    guard let ascending else {
        setColor(cr, cSecondary.0, cSecondary.1, cSecondary.2)
        cairo_set_line_width(cr, 1.2)
        let inset = Double(rect.width) * 0.15
        for step in 1...3 {
            let y = Double(rect.minY) + Double(rect.height) * (Double(step) / 4)
            cairo_move_to(cr, Double(rect.minX) + inset, y)
            cairo_line_to(cr, Double(rect.maxX) - inset, y)
        }
        cairo_stroke(cr)
        return
    }
    let apexY = ascending ? Double(rect.minY) : Double(rect.maxY)
    let baseY = ascending ? Double(rect.maxY) : Double(rect.minY)
    let inset = Double(rect.width) * 0.18
    setColor(cr, cAccent.0, cAccent.1, cAccent.2)
    cairo_move_to(cr, Double(rect.midX), apexY)
    cairo_line_to(cr, Double(rect.maxX) - inset, baseY)
    cairo_line_to(cr, Double(rect.minX) + inset, baseY)
    cairo_close_path(cr)
    cairo_fill(cr)
}

/// Funnel pictograph, filled in the accent colour when the column is filtered
/// and lightly stroked otherwise. Geometry from drawFilterGlyph.
func drawFilterGlyph(_ cr: OpaquePointer?, _ rect: CGRect, active: Bool) {
    guard rect.width > 0, rect.height > 0 else { return }
    let stemHalf = Double(rect.width) * 0.12
    let topInset = Double(rect.width) * 0.08
    let neckY = Double(rect.minY) + Double(rect.height) * 0.55
    let midX = Double(rect.midX)
    cairo_move_to(cr, Double(rect.minX) + topInset, Double(rect.minY))
    cairo_line_to(cr, Double(rect.maxX) - topInset, Double(rect.minY))
    cairo_line_to(cr, midX + stemHalf, neckY)
    cairo_line_to(cr, midX + stemHalf, Double(rect.maxY))
    cairo_line_to(cr, midX - stemHalf, Double(rect.maxY))
    cairo_line_to(cr, midX - stemHalf, neckY)
    cairo_close_path(cr)
    if active {
        setColor(cr, cAccent.0, cAccent.1, cAccent.2)
        cairo_fill(cr)
    } else {
        setColor(cr, cSecondary.0, cSecondary.1, cSecondary.2)
        cairo_set_line_width(cr, 1.2)
        cairo_stroke(cr)
    }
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
        app.clampFirstRow(height: h)
        let rowsPerPage = app.visibleRowCount(height: h) + 1
        let first = app.firstRow
        let last = min(first + rowsPerPage, app.store?.totalRowCount ?? 0)
        // NOTE: page loads are deliberately NOT requested here. Requesting on
        // every frame queues a page for every position scrolled through, and
        // RowStore serves them FIFO with no cancellation -- so the page you
        // actually stopped on ends up behind all of them. `settleTick` below
        // requests only the range you came to rest on.
        app.pendingRange = first..<last
        app.drawnRows = max(0, last - first)

        var y = headerHeight
        for index in first..<max(first, last) {
            if index % 2 == 1 {
                setColor(cr, cBanding.0, cBanding.1, cBanding.2)
                cairo_rectangle(cr, 0, y, w, rowHeight)
                cairo_fill(cr)
            }
            if let cells = app.store?.row(at: index) {
                let term = app.coordinator.searchTermLower
                let current = app.coordinator.currentMatch
                for display in visibleColumns {
                    let source = columns.sourceIndex(displayIndex: display)
                    guard source < cells.count else { continue }
                    let cellX = Double(columns.xPosition(displayIndex: display)) + dx
                    let cellW = Double(columns.displayWidths[display])

                    // Search highlight painted UNDER the text; the focused
                    // match wins over "some other match in this row", exactly
                    // as RowContentView does.
                    if !term.isEmpty {
                        var fill: (Double, Double, Double)?
                        if current?.row == index && current?.col == source {
                            fill = (1.0, 0.72, 0.30)
                        } else if case .text(let t) = cells[source],
                                  t.lowercased().contains(term) {
                            fill = (1.0, 0.95, 0.60)
                        }
                        if let fill {
                            setColor(cr, fill.0, fill.1, fill.2)
                            cairo_rectangle(cr, cellX, y, cellW, rowHeight)
                            cairo_fill(cr)
                        }
                    }

                    // A .null cell draws BLANK, not a "NULL" literal --
                    // RowContentView's documented choice.
                    let value: String
                    switch cells[source] {
                    case .null:
                        value = ""
                    case .text(let t):
                        value = t
                    }
                    setColor(cr, cLabel.0, cLabel.1, cLabel.2)
                    showText(cr, text, value, cellX + cellPad, y, cellW - cellPad * 2)
                }
            }
            y += rowPitch
        }

        // Right grid line per column at cellRight - 0.5, matching RowContentView.
        setColor(cr, cGridLine.0, cGridLine.1, cGridLine.2)
        cairo_set_line_width(cr, 0.5)
        for display in visibleColumns {
            let edge = Double(columns.xPosition(displayIndex: display)
                + columns.displayWidths[display]) + dx
            cairo_move_to(cr, edge - 0.5, 0)
            cairo_line_to(cr, edge - 0.5, h)
        }
        cairo_stroke(cr)

        // Header last, so no row can overdraw it
        setColor(cr, cHeaderBg.0, cHeaderBg.1, cHeaderBg.2)
        cairo_rectangle(cr, 0, 0, w, headerHeight)
        cairo_fill(cr)
        setColor(cr, cSeparator.0, cSeparator.1, cSeparator.2)
        cairo_set_line_width(cr, 1)
        cairo_move_to(cr, 0, headerHeight - 0.5)
        cairo_line_to(cr, w, headerHeight - 0.5)
        cairo_stroke(cr)

        let names = app.names
        let types = app.coordinator.headerView?.columnTypes ?? []
        let indicator = app.sortIndicator
        let filtered = app.coordinator.headerView?.filteredColumns ?? []
        let searched = app.coordinator.headerView?.searchedColumns ?? []
        // The column NAME is the thing you scan for, so it carries the weight;
        // the type is supporting detail.
        let nameFont = pango_font_description_from_string("Sans Bold 10")
        let typeFont = pango_font_description_from_string("Sans 8")
        let labelY = (headerHeight - 16) / 2
        let glyphTop = (headerHeight - 11) / 2
        for display in visibleColumns {
            let source = columns.sourceIndex(displayIndex: display)
            guard source < names.count else { continue }
            let cellX = Double(columns.xPosition(displayIndex: display)) + dx
            let cellW = Double(columns.displayWidths[display])

            // A column whose NAME matches the search term gets a quiet tint.
            if searched.contains(source) {
                setColor(cr, 1.0, 0.93, 0.70)
                cairo_rectangle(cr, cellX, 0, cellW, headerHeight)
                cairo_fill(cr)
            }

            // Glyph gutter: sort zone then filter zone, both leading.
            let sortRect = CGRect(x: cellX + 2, y: glyphTop, width: sortZone - 4, height: 11)
            drawSortGlyph(cr, sortRect,
                          ascending: indicator?.sourceIndex == source ? indicator?.ascending : nil)
            let filterRect = CGRect(x: cellX + sortZone + 2, y: glyphTop,
                                    width: filterZone - 4, height: 11)
            drawFilterGlyph(cr, filterRect, active: filtered.contains(source))

            // "name (TYPE)" -- the name bold in the label colour, the type
            // smaller and secondary.
            let labelX = cellX + gutter + labelGap
            let available = cellW - gutter - labelGap - 4
            pango_layout_set_font_description(text, nameFont)
            setColor(cr, cLabel.0, cLabel.1, cLabel.2)
            showText(cr, text, names[source], labelX, labelY, available)
            if source < types.count, !types[source].isEmpty {
                var nameWidth: Int32 = 0
                pango_layout_set_text(text, names[source], -1)
                pango_layout_get_pixel_size(text, &nameWidth, nil)
                let typeX = labelX + Double(nameWidth) + 5
                let typeRoom = available - Double(nameWidth) - 5
                pango_layout_set_font_description(text, typeFont)
                // Only show the type if it fits WHOLE: a truncated "VAR…" is
                // noise, and the name is what matters in a narrow column.
                var typeWidth: Int32 = 0
                pango_layout_set_text(text, types[source], -1)
                pango_layout_get_pixel_size(text, &typeWidth, nil)
                if Double(typeWidth) <= typeRoom {
                    setColor(cr, cSecondary.0, cSecondary.1, cSecondary.2)
                    showText(cr, text, types[source], typeX, labelY + 2, typeRoom)
                }
            }
            pango_layout_set_font_description(text, font)
        }
        pango_font_description_free(nameFont)
        pango_font_description_free(typeFont)

        // Minimap: scroll-position overview, bottom-right. The geometry is
        // MinimapOverlayView's, copied verbatim into the shim and under test.
        if let store = app.store, store.totalRowCount > 0 {
            let size = MinimapOverlayView.size
            let margin = MinimapOverlayView.containerMargin
            let frame = CGRect(x: CGFloat(w) - size.width - margin,
                               y: CGFloat(h) - size.height - margin,
                               width: size.width, height: size.height)
            app.minimapFrame = frame

            setColor(cr, 0.98, 0.98, 0.99)
            cairo_rectangle(cr, Double(frame.minX), Double(frame.minY),
                            Double(frame.width), Double(frame.height))
            cairo_fill_preserve(cr)
            setColor(cr, 0.78, 0.78, 0.82)
            cairo_set_line_width(cr, 1)
            cairo_stroke(cr)

            let inset = MinimapOverlayView.areaInset
            let area = frame.insetBy(dx: inset, dy: inset)
            let rows = CGFloat(store.totalRowCount)
            let visible = CGFloat(app.visibleRowCount(height: h))
            let contentWidth = max(columns.totalContentWidth, 1)
            let indicator = MinimapOverlayView.indicatorFrame(
                area: area,
                fx: CGFloat(app.scrollX) / contentWidth,
                fy: CGFloat(app.firstRow) / rows,
                fw: min(1, CGFloat(w) / contentWidth),
                fh: min(1, visible / rows))
            setColor(cr, 0.35, 0.55, 0.85)
            cairo_rectangle(cr, Double(indicator.minX), Double(indicator.minY),
                            Double(indicator.width), Double(indicator.height))
            cairo_fill(cr)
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
                               Double, Double, gpointer?) -> Void = { gesture, nPress, x, y, _ in
    MainActor.assumeIsolated {
        guard let app else { return }
        // Minimap click-to-jump takes precedence over anything beneath it.
        if app.minimapFrame.contains(CGPoint(x: x, y: y)), let store = app.store {
            let inset = MinimapOverlayView.areaInset
            let area = app.minimapFrame.insetBy(dx: inset, dy: inset)
            let fy = min(max((CGFloat(y) - area.minY) / max(area.height, 1), 0), 1)
            let target = Int(fy * CGFloat(store.totalRowCount))
            let h = Double(gtk_widget_get_height(gtkWidget(app.area)))
            app.firstRow = 0
            app.scrollTo(row: target, height: h)
            app.clampFirstRow(height: h)
            gtk_adjustment_set_value(app.vadj, Double(app.firstRow))
            app.redraw()
            return
        }
        if y >= headerHeight {
            // Body: a double-click starts editing that cell.
            guard nPress >= 2, let display = column(at: x), let store = app.store else { return }
            let row = app.firstRow + Int((y - headerHeight) / rowPitch)
            guard row < store.totalRowCount else { return }
            beginCellEdit(row: row, displayColumn: display, at: CGPoint(x: x, y: y))
            return
        }
        if let edge = columnEdge(at: x) {
            app.resizingColumn = edge
            app.resizeStartWidth = Double(app.layout?.displayWidths[edge] ?? 0)
            return
        }
        // The filter glyph's own zone opens the quick filter on a PRIMARY
        // click, matching the macOS header's glyph affordance.
        if let display = column(at: x), let columns = app.layout {
            let left = Double(columns.xPosition(displayIndex: display)) - app.scrollX
            let zone = GridTableHeaderView.filterGlyphZoneX(columnLeft: CGFloat(left))
            if x >= Double(zone.left), x <= Double(zone.right) {
                presentFilterPopover(displayIndex: display, anchorX: x)
                return
            }
        }
        // Defer: this is a sort only if the press does not turn into a drag.
        app.pressedColumn = column(at: x)
        app.didDragColumn = false
    }
}

let onReleased: @convention(c) (OpaquePointer?, Int32,
                                Double, Double, gpointer?) -> Void = { _, _, _, _, _ in
    MainActor.assumeIsolated {
        guard let app else { return }
        defer {
            app.resizingColumn = nil
            app.pressedColumn = nil
            app.didDragColumn = false
        }
        guard app.resizingColumn == nil, !app.didDragColumn,
              let display = app.pressedColumn, let columns = app.layout else { return }
        app.coordinator.toggleSort(columnSourceIndex: columns.sourceIndex(displayIndex: display))
        app.attachHooks()
        app.firstRow = 0
        gtk_adjustment_set_value(app.vadj, 0)
        if let area = app.area {
            app.syncAdjustments()
        }
        app.redraw()
    }
}

/// Pushes a mutated layout back through the coordinator's own reorder hook, so
/// header and grid stay in step exactly as they do on macOS.
@MainActor
func applyLayout(_ columns: ColumnLayout) {
    guard let app else { return }
    app.coordinator.headerView?.columnLayout = columns
    app.coordinator.headerView?.onColumnsReordered?(Array(0..<columns.columnCount))
    app.coordinator.gridView?.columnLayout = columns
    if let area = app.area {
        app.syncAdjustments()
    }
    app.redraw()
}

let onDragUpdate: @convention(c) (OpaquePointer?, Double, Double,
                                  gpointer?) -> Void = { gesture, offsetX, _, _ in
    MainActor.assumeIsolated {
        guard let app, var columns = app.layout else { return }

        if let display = app.resizingColumn {
            let source = columns.sourceIndex(displayIndex: display)
            columns.setWidth(CGFloat(app.resizeStartWidth + offsetX), forColumn: source)
            applyLayout(columns)
            return
        }

        // Reorder: only once the press has travelled past the threshold, so a
        // sloppy click still sorts.
        guard let from = app.pressedColumn,
              abs(offsetX) > Double(GridTableHeaderView.dragThreshold) else { return }
        var startX: Double = 0
        var startY: Double = 0
        gtk_gesture_drag_get_start_point(gesture, &startX, &startY)
        guard let to = column(at: startX + offsetX), to != from else { return }
        columns.moveColumn(from: from, to: to)
        app.pressedColumn = to
        app.didDragColumn = true
        applyLayout(columns)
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
                           GdkModifierType, gpointer?) -> gboolean = { _, keyval, _, state, _ in
    MainActor.assumeIsolated {
        guard let app, let area = app.area, let store = app.store else { return 0 }
        let h = Double(gtk_widget_get_height(area))
        let page = app.visibleRowCount(height: h)
        let ctrl = (state.rawValue & GDK_CONTROL_MASK.rawValue) != 0
        if ctrl, keyval == UInt32(GDK_KEY_z) {
            app.coordinator.undoEdit()
            app.updateTitle()
            app.redraw()
            return 1
        }
        let shift = (state.rawValue & GDK_SHIFT_MASK.rawValue) != 0
        // Ctrl+D: dump live scroll geometry, for reporting a scrolling problem
        // from a real window rather than a scripted one.
        if ctrl, keyval == UInt32(GDK_KEY_d) {
            let value = gtk_adjustment_get_value(app.vadj)
            let upper = gtk_adjustment_get_upper(app.vadj)
            let page = gtk_adjustment_get_page_size(app.vadj)
            let hUpper = gtk_adjustment_get_upper(app.hadj)
            let hPage = gtk_adjustment_get_page_size(app.hadj)
            let hValue = gtk_adjustment_get_value(app.hadj)
            print("""
            viewport      \(Int(app.viewportWidth))x\(Int(app.viewportHeight))
            visible rows  \(app.visibleRowCount(height: app.viewportHeight))  (pitch \(rowPitch))
            vadj          value=\(Int(value)) upper=\(Int(upper)) page=\(Int(page)) \
            max=\(Int(max(0, upper - page)))
            hadj          value=\(Int(hValue)) upper=\(Int(hUpper)) page=\(Int(hPage))
            firstRow      \(app.firstRow)   drawn=\(app.drawnRows)   total=\(store.totalRowCount)
            scrollX       \(Int(app.scrollX))  contentWidth=\(Int(app.layout?.totalContentWidth ?? 0))
            """)
            fflush(stdout)
            return 1
        }
        if ctrl, keyval == UInt32(GDK_KEY_e) {
            guard let window = app.window else { return 1 }
            let dialog = gtk_file_dialog_new()
            let base = app.fileURL?.deletingPathExtension().lastPathComponent ?? "export"
            gtk_file_dialog_set_initial_name(dialog, "\(base).csv")
            gtk_file_dialog_save(dialog, gtkCast(window, to: GtkWindow.self), nil,
                                 onExportReady, nil)
            return 1
        }
        if ctrl, keyval == UInt32(GDK_KEY_o) {
            guard let window = app.window else { return 1 }
            let dialog = gtk_file_dialog_new()
            gtk_file_dialog_open(dialog, gtkCast(window, to: GtkWindow.self), nil,
                                 onAttachReady, nil)
            return 1
        }
        if ctrl, shift, keyval == UInt32(GDK_KEY_s) || keyval == UInt32(GDK_KEY_S) {
            presentSaveAs()
            return 1
        }
        if ctrl, keyval == UInt32(GDK_KEY_s) {
            guard app.coordinator.isEditing, let url = app.fileURL else { return 1 }
            if let problem = app.writeEdits(toPath: url.path) {
                FileHandle.standardError.write(Data("tvtv-gtk: \(problem)\n".utf8))
            } else {
                print("saved \(url.path)")
            }
            return 1
        }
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

let onSearchChanged: @convention(c) (OpaquePointer?, gpointer?) -> Void = { entry, _ in
    MainActor.assumeIsolated {
        guard let app, let entry else { return }
        let text = String(cString: gtk_editable_get_text(entry))
        app.coordinator.searchTerm = text
        if let match = app.coordinator.currentMatch, let area = app.area {
            app.scrollTo(row: match.row, height: Double(gtk_widget_get_height(area)))
        }
        app.updateStatus()
        app.redraw()
    }
}

@MainActor
func advanceMatch(previous: Bool) {
    guard let app, let area = app.area else { return }
    if previous { app.coordinator.previousMatch() } else { app.coordinator.nextMatch() }
    if let match = app.coordinator.currentMatch {
        app.scrollTo(row: match.row, height: Double(gtk_widget_get_height(area)))
    }
    app.updateStatus()
    app.redraw()
}

let onSearchActivate: @convention(c) (OpaquePointer?, gpointer?) -> Void = { _, _ in
    MainActor.assumeIsolated { advanceMatch(previous: false) }
}

/// Shift+Return steps backwards, matching the app's Cmd-G / Shift-Cmd-G pair.
let onSearchKey: @convention(c) (OpaquePointer?, guint, guint,
                                 GdkModifierType, gpointer?) -> gboolean = { _, keyval, _, state, _ in
    MainActor.assumeIsolated {
        guard keyval == UInt32(GDK_KEY_Return) || keyval == UInt32(GDK_KEY_KP_Enter) else { return 0 }
        let shift = (state.rawValue & GDK_SHIFT_MASK.rawValue) != 0
        advanceMatch(previous: shift)
        return 1
    }
}

let onFilterApply: @convention(c) (OpaquePointer?, gpointer?) -> Void = { _, _ in
    MainActor.assumeIsolated {
        guard let app, let name = app.filterColumnName else { return }
        // Unchecked means EXCLUDED, matching QuickFilterPopover's contract.
        var excluded = Set<String>()
        for entry in app.filterChecks {
            guard let button = entry.button else { continue }
            if gtk_check_button_get_active(gtkCast(button, to: GtkCheckButton.self)) == 0 {
                excluded.insert(entry.value)
            }
        }
        app.coordinator.setExcluded(excluded, forColumn: name)
        app.attachHooks()          // setExcluded rebuilds the store
        app.firstRow = 0
        if let area = app.area {
            app.syncAdjustments()
        }
        gtk_adjustment_set_value(app.vadj, 0)
        if let popover = app.filterPopover {
            gtk_popover_popdown(gtkCast(popover, to: GtkPopover.self))
        }
        app.updateStatus()
        app.redraw()
    }
}

let onFilterCancel: @convention(c) (OpaquePointer?, gpointer?) -> Void = { _, _ in
    MainActor.assumeIsolated {
        guard let popover = app?.filterPopover else { return }
        gtk_popover_popdown(gtkCast(popover, to: GtkPopover.self))
    }
}

/// Builds and shows the quick-filter checklist for a header column. The values
/// and the exclusion semantics come from the coordinator; this is presentation.
@MainActor
func presentFilterPopover(displayIndex: Int, anchorX: Double) {
    guard let app, let columns = app.layout, let area = app.area else { return }
    let source = columns.sourceIndex(displayIndex: displayIndex)
    let names = app.names
    guard source < names.count else { return }
    let name = names[source]

    let values = app.coordinator.fetchDistinctValues(forColumn: name, limit: 500)
    let excluded = app.coordinator.excludedValues[name] ?? []

    // Tear down any previous popover before building the next.
    if let old = app.filterPopover {
        gtk_widget_unparent(gtkWidget(old))
        app.filterPopover = nil
    }
    app.filterColumnName = name
    app.filterChecks = []

    let list = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2)
    for value in [DataGridCoordinator.nullSentinel] + values {
        let check = gtk_check_button_new_with_label(value)
        gtk_check_button_set_active(gtkCast(check, to: GtkCheckButton.self),
                                    excluded.contains(value) ? 0 : 1)
        gtk_box_append(gtkCast(list, to: GtkBox.self), gtkWidget(check))
        app.filterChecks.append((value, check))
    }

    let scroller = gtk_scrolled_window_new()
    gtk_scrolled_window_set_child(OpaquePointer(gtkWidget(scroller)), gtkWidget(list))
    gtk_widget_set_size_request(gtkWidget(scroller), 240, 280)

    let cancel = gtk_button_new_with_label("Cancel")
    let apply = gtk_button_new_with_label("Done")
    connect(UnsafeMutableRawPointer(gtkWidget(cancel)), "clicked",
            unsafeBitCast(onFilterCancel, to: GCallback.self))
    connect(UnsafeMutableRawPointer(gtkWidget(apply)), "clicked",
            unsafeBitCast(onFilterApply, to: GCallback.self))
    let buttons = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)
    gtk_widget_set_halign(gtkWidget(buttons), GTK_ALIGN_END)
    gtk_box_append(gtkCast(buttons, to: GtkBox.self), gtkWidget(cancel))
    gtk_box_append(gtkCast(buttons, to: GtkBox.self), gtkWidget(apply))

    let title = gtk_label_new(name)
    gtk_widget_set_halign(gtkWidget(title), GTK_ALIGN_START)
    let content = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8)
    gtk_widget_set_margin_top(gtkWidget(content), 8)
    gtk_widget_set_margin_bottom(gtkWidget(content), 8)
    gtk_widget_set_margin_start(gtkWidget(content), 8)
    gtk_widget_set_margin_end(gtkWidget(content), 8)
    gtk_box_append(gtkCast(content, to: GtkBox.self), gtkWidget(title))
    gtk_box_append(gtkCast(content, to: GtkBox.self), gtkWidget(scroller))
    gtk_box_append(gtkCast(content, to: GtkBox.self), gtkWidget(buttons))

    let popover = gtk_popover_new()
    gtk_popover_set_child(gtkCast(popover, to: GtkPopover.self), gtkWidget(content))
    gtk_widget_set_parent(gtkWidget(popover), gtkWidget(area))
    var anchor = GdkRectangle(x: Int32(anchorX), y: 0, width: 1, height: Int32(headerHeight))
    gtk_popover_set_pointing_to(gtkCast(popover, to: GtkPopover.self), &anchor)
    app.filterPopover = popover
    gtk_popover_popup(gtkCast(popover, to: GtkPopover.self))
}

/// Secondary click on a header opens that column's quick filter -- the same
/// affordance GridTableHeaderView.onColumnFilterRequested uses on macOS.
let onSecondary: @convention(c) (OpaquePointer?, Int32, Double, Double,
                                 gpointer?) -> Void = { _, _, x, y, _ in
    MainActor.assumeIsolated {
        guard y < headerHeight, let display = column(at: x) else { return }
        presentFilterPopover(displayIndex: display, anchorX: x)
    }
}

/// Open a file into the primary `data` view, replacing whatever is there --
/// the toolbar's Open and Reload both land here.
@MainActor
func openPath(_ url: URL) {
    guard let app else { return }
    do {
        removeVortexTemporary()
        // A previously-ATTACHed database keeps `src` bound; drop it so a
        // second open of a .duckdb file does not fail.
        try? app.connection.execute("DROP VIEW IF EXISTS data")
        try? app.connection.execute("DETACH src")
        try openFile(app.connection, url.path)
        let schema = try app.connection.query("SELECT * FROM data LIMIT 0")
        let columns: [ColumnInfo] = (0..<Int(schema.columnCount)).map { index in
            ColumnInfo(name: schema.columnName(at: DBInt(index)),
                       sourceIndex: index,
                       type: ColumnInfo.sqlTypeName(for: schema[DBInt(index)].underlyingDatabaseType))
        }
        app.fileURL = url
        app.sourceColumns = columns
        app.sourceView = "data"
        app.currentViewName = "data"
        app.coordinator.switchTo(view: "data", columns: columns)
        app.attachHooks()
        app.firstRow = 0
        app.scrollX = 0
        gtk_adjustment_set_value(app.vadj, 0)
        gtk_adjustment_set_value(app.hadj, 0)
        app.syncAdjustments()
        app.updateTitle()
        app.updateToolbar()
        app.updateStatus()
        app.redraw()
    } catch {
        FileHandle.standardError.write(
            Data("tvtv-gtk: \(error.localizedDescription)\n".utf8))
    }
}

let onOpenReady: @convention(c) (UnsafeMutablePointer<_GObject>?, OpaquePointer?,
                                 UnsafeMutableRawPointer?) -> Void = { source, result, _ in
    MainActor.assumeIsolated {
        guard let source else { return }
        var error: UnsafeMutablePointer<GError>? = nil
        guard let file = gtk_file_dialog_open_finish(OpaquePointer(source), result, &error) else {
            if let error { g_error_free(error) }
            return
        }
        defer { g_object_unref(UnsafeMutableRawPointer(file)) }
        guard let raw = g_file_get_path(file) else { return }
        let path = String(cString: raw)
        g_free(raw)
        openPath(URL(fileURLWithPath: path))
    }
}

// MARK: - toolbar actions

@MainActor func presentOpen() {
    guard let app, let window = app.window else { return }
    gtk_file_dialog_open(gtk_file_dialog_new(), gtkCast(window, to: GtkWindow.self), nil,
                         onOpenReady, nil)
}

@MainActor func presentAttach() {
    guard let app, let window = app.window else { return }
    gtk_file_dialog_open(gtk_file_dialog_new(), gtkCast(window, to: GtkWindow.self), nil,
                         onAttachReady, nil)
}

@MainActor func presentExport() {
    guard let app, let window = app.window else { return }
    let dialog = gtk_file_dialog_new()
    let base = app.fileURL?.deletingPathExtension().lastPathComponent ?? "export"
    gtk_file_dialog_set_initial_name(dialog, "\(base).csv")
    gtk_file_dialog_save(dialog, gtkCast(window, to: GtkWindow.self), nil, onExportReady, nil)
}

@MainActor func reloadFile() {
    guard let app, let url = app.fileURL else { return }
    openPath(url)
}

/// Toggle editing. Turning it OFF discards the edit table, as the macOS
/// toolbar's pencil does.
@MainActor func toggleEditing() {
    guard let app else { return }
    if app.coordinator.isEditing {
        app.coordinator.switchTo(view: app.sourceView, columns: app.sourceColumns)
        app.currentViewName = app.sourceView
    } else {
        _ = app.coordinator.beginEditing()
    }
    app.attachHooks()
    app.firstRow = 0
    app.syncAdjustments()
    app.updateTitle()
    app.updateToolbar()
    app.redraw()
}

@MainActor func saveInPlace() {
    guard let app, app.coordinator.isEditing, let url = app.fileURL else { return }
    if let problem = app.writeEdits(toPath: url.path) {
        FileHandle.standardError.write(Data("tvtv-gtk: \(problem)\n".utf8))
    } else {
        print("saved \(url.path)")
    }
}

let onOpenClicked:   @convention(c) (OpaquePointer?, gpointer?) -> Void = { _, _ in
    MainActor.assumeIsolated { presentOpen() } }
let onAttachClicked: @convention(c) (OpaquePointer?, gpointer?) -> Void = { _, _ in
    MainActor.assumeIsolated { presentAttach() } }
let onReloadClicked: @convention(c) (OpaquePointer?, gpointer?) -> Void = { _, _ in
    MainActor.assumeIsolated { reloadFile() } }
let onExportClicked: @convention(c) (OpaquePointer?, gpointer?) -> Void = { _, _ in
    MainActor.assumeIsolated { presentExport() } }
let onEditClicked:   @convention(c) (OpaquePointer?, gpointer?) -> Void = { _, _ in
    MainActor.assumeIsolated { toggleEditing() } }
let onSaveClicked:   @convention(c) (OpaquePointer?, gpointer?) -> Void = { _, _ in
    MainActor.assumeIsolated { saveInPlace() } }

/// Export completion: chosen path -> COPY the current view to CSV.
let onExportReady: @convention(c) (UnsafeMutablePointer<_GObject>?, OpaquePointer?,
                                   UnsafeMutableRawPointer?) -> Void = { source, result, _ in
    MainActor.assumeIsolated {
        guard let source else { return }
        var error: UnsafeMutablePointer<GError>? = nil
        guard let file = gtk_file_dialog_save_finish(OpaquePointer(source), result, &error) else {
            if let error { g_error_free(error) }
            return
        }
        defer { g_object_unref(UnsafeMutableRawPointer(file)) }
        guard let raw = g_file_get_path(file) else { return }
        let path = String(cString: raw)
        g_free(raw)
        if let problem = exportCSV(to: path) {
            FileHandle.standardError.write(Data("tvtv-gtk: \(problem)\n".utf8))
        } else {
            print("exported \(path)")
        }
    }
}

/// Attach completion: chosen file -> a queryable view.
let onAttachReady: @convention(c) (UnsafeMutablePointer<_GObject>?, OpaquePointer?,
                                   UnsafeMutableRawPointer?) -> Void = { source, result, _ in
    MainActor.assumeIsolated {
        guard let app, let source else { return }
        var error: UnsafeMutablePointer<GError>? = nil
        guard let file = gtk_file_dialog_open_finish(OpaquePointer(source), result, &error) else {
            if let error { g_error_free(error) }
            return
        }
        defer { g_object_unref(UnsafeMutableRawPointer(file)) }
        guard let raw = g_file_get_path(file) else { return }
        let path = String(cString: raw)
        g_free(raw)
        do {
            let name = try attachFile(URL(fileURLWithPath: path))
            gtk_label_set_text(OpaquePointer(app.statusLabel!), "attached as \(name)")
        } catch {
            FileHandle.standardError.write(
                Data("tvtv-gtk: \(error.localizedDescription)\n".utf8))
        }
    }
}

/// Save As completion: pull the chosen path off the GAsyncResult and write.
/// Runs the SQL box's contents through the coordinator, which republishes the
/// grid against `query_result`. An empty box returns to the file's own view.
/// The identifier fragment under the caret: the run of identifier characters
/// immediately before it. `sqlCompletions` wants exactly this, and returns
/// nothing for an empty prefix.
func identifierFragment(in text: String, caret: Int) -> (text: String, start: Int)? {
    let characters = Array(text)
    let end = min(max(caret, 0), characters.count)
    var start = end
    while start > 0 {
        let c = characters[start - 1]
        guard c.isLetter || c.isNumber || c == "_" else { break }
        start -= 1
    }
    guard start < end else { return nil }
    return (String(characters[start..<end]), start)
}

/// Replace the fragment under the caret with `suggestion`.
@MainActor
func acceptCompletion(_ suggestion: String) {
    guard let app, let entry = app.sqlEntry else { return }
    let editable = OpaquePointer(gtkWidget(entry))
    let text = String(cString: gtk_editable_get_text(editable))
    let caret = Int(gtk_editable_get_position(editable))
    guard let fragment = identifierFragment(in: text, caret: caret) else { return }
    var characters = Array(text)
    characters.replaceSubrange(fragment.start..<(fragment.start + fragment.text.count),
                               with: Array(suggestion))
    gtk_editable_set_text(editable, String(characters))
    gtk_editable_set_position(editable, Int32(fragment.start + suggestion.count))
    dismissCompletions()
}

@MainActor
func dismissCompletions() {
    guard let app, let popover = app.completionPopover else { return }
    gtk_popover_popdown(gtkCast(popover, to: GtkPopover.self))
}

let onCompletionClicked: @convention(c) (OpaquePointer?, gpointer?) -> Void = { button, _ in
    MainActor.assumeIsolated {
        guard let button else { return }
        let label = gtk_button_get_label(gtkCast(
            UnsafeMutableRawPointer(button).assumingMemoryBound(to: GtkWidget.self),
            to: GtkButton.self))
        guard let label else { return }
        acceptCompletion(String(cString: label))
    }
}

/// Recompute suggestions from the tested `sqlCompletions` and show them.
let onSQLChanged: @convention(c) (OpaquePointer?, gpointer?) -> Void = { entry, _ in
    MainActor.assumeIsolated {
        guard let app, let entry, let sqlEntry = app.sqlEntry else { return }
        let text = String(cString: gtk_editable_get_text(entry))
        let caret = Int(gtk_editable_get_position(entry))
        guard let fragment = identifierFragment(in: text, caret: caret) else {
            app.completionSuggestions = []
            dismissCompletions()
            return
        }
        let tables = ["data", DataGridCoordinator.queryResultView]
        let suggestions = sqlCompletions(prefix: fragment.text,
                                         tables: tables,
                                         columns: app.sourceColumns.map(\.name))
        app.completionSuggestions = Array(suggestions.prefix(8))
        guard !app.completionSuggestions.isEmpty else {
            dismissCompletions()
            return
        }

        if let old = app.completionPopover {
            gtk_widget_unparent(gtkWidget(old))
            app.completionPopover = nil
        }
        let list = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)
        for suggestion in app.completionSuggestions {
            let button = gtk_button_new_with_label(suggestion)
            gtk_button_set_has_frame(gtkCast(button, to: GtkButton.self), 0)
            gtk_widget_set_halign(gtkWidget(button), GTK_ALIGN_FILL)
            connect(UnsafeMutableRawPointer(gtkWidget(button)), "clicked",
                    unsafeBitCast(onCompletionClicked, to: GCallback.self))
            gtk_box_append(gtkCast(list, to: GtkBox.self), gtkWidget(button))
        }
        let popover = gtk_popover_new()
        // autohide would grab focus away from the entry mid-typing.
        gtk_popover_set_autohide(gtkCast(popover, to: GtkPopover.self), 0)
        gtk_popover_set_child(gtkCast(popover, to: GtkPopover.self), gtkWidget(list))
        gtk_widget_set_parent(gtkWidget(popover), gtkWidget(sqlEntry))
        gtk_popover_set_position(gtkCast(popover, to: GtkPopover.self), GTK_POS_BOTTOM)
        app.completionPopover = popover
        gtk_popover_popup(gtkCast(popover, to: GtkPopover.self))
    }
}

/// Tab accepts the first suggestion; Escape dismisses.
let onSQLKey: @convention(c) (OpaquePointer?, guint, guint,
                              GdkModifierType, gpointer?) -> gboolean = { _, keyval, _, _, _ in
    MainActor.assumeIsolated {
        guard let app else { return 0 }
        if keyval == UInt32(GDK_KEY_Escape) {
            dismissCompletions()
            return 1
        }
        guard keyval == UInt32(GDK_KEY_Tab), let first = app.completionSuggestions.first
        else { return 0 }
        acceptCompletion(first)
        return 1
    }
}

/// Attach another file as a queryable view, mirroring DataSource.attach:
/// a sanitised identifier from the file's base name, never clashing with
/// `data`. The attached name is then usable from the SQL box.
@MainActor
func attachFile(_ url: URL) throws -> String {
    guard let app else { throw OpenFailure(message: "not ready") }
    let path = url.path.replacingOccurrences(of: "'", with: "''")
    let source: String
    switch url.pathExtension.lowercased() {
    case "parquet": source = "read_parquet('\(path)')"
    case "csv", "tsv": source = "read_csv('\(path)', auto_detect=true)"
    default: throw OpenFailure(message: "cannot attach .\(url.pathExtension) (parquet, csv, tsv)")
    }
    var name = String(url.deletingPathExtension().lastPathComponent
        .map { $0.isLetter || $0.isNumber || $0 == "_" ? $0 : "_" })
    if name.isEmpty || !(name.first?.isLetter ?? false) { name = "t_" + name }
    if name == "data" { name = "t_" + name }
    let quoted = name.replacingOccurrences(of: "\"", with: "\"\"")
    try app.connection.execute(
        "CREATE OR REPLACE VIEW \"\(quoted)\" AS SELECT * FROM \(source)")
    return name
}

/// Export the current view to CSV -- COPY (SELECT * FROM <view>) TO ... as
/// AppModel.exportCSV does.
@MainActor
func exportCSV(to path: String) -> String? {
    guard let app else { return "not ready" }
    let view = app.coordinator.isEditing ? DataGridCoordinator.editView : app.currentViewName
    let escaped = path.replacingOccurrences(of: "'", with: "''")
    do {
        try app.connection.execute(
            "COPY (SELECT * FROM \"\(view)\") TO '\(escaped)' (FORMAT CSV, HEADER)")
        return nil
    } catch {
        return "export failed: \(error)"
    }
}

let onRunQuery: @convention(c) (OpaquePointer?, gpointer?) -> Void = { entry, _ in
    MainActor.assumeIsolated {
        guard let app, let entry else { return }
        dismissCompletions()
        let sql = String(cString: gtk_editable_get_text(entry))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if sql.isEmpty {
            app.coordinator.switchTo(view: app.sourceView, columns: app.sourceColumns)
            app.currentViewName = app.sourceView
            app.attachHooks()
            app.firstRow = 0
            app.updateStatus()
            app.updateTitle()
            app.redraw()
            return
        }
        Task { @MainActor in
            do {
                try await app.coordinator.runQuery(sql)
                app.currentViewName = DataGridCoordinator.queryResultView
                app.attachHooks()
                app.firstRow = 0
                gtk_adjustment_set_value(app.vadj, 0)
                if let area = app.area {
                    app.syncAdjustments()
                }
                gtk_label_set_text(OpaquePointer(app.statusLabel!),
                                   "\(app.coordinator.totalRowCount) rows")
                app.updateTitle()
                app.redraw()
            } catch {
                // duckdb-swift surfaces most failures as
                // `connectionQueryError(reason: nil)` with no detail, so echo
                // the query back -- that is the only useful context available.
                let message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
                gtk_label_set_text(OpaquePointer(app.statusLabel!), "query failed")
                FileHandle.standardError.write(
                    Data("tvtv-gtk: query failed: \(message)\n  \(sql)\n".utf8))
            }
        }
    }
}

let onSaveAsReady: @convention(c) (UnsafeMutablePointer<_GObject>?, OpaquePointer?,
                                   UnsafeMutableRawPointer?) -> Void = { source, result, _ in
    MainActor.assumeIsolated {
        guard let app, let source else { return }
        let dialog = OpaquePointer(source)
        var error: UnsafeMutablePointer<GError>? = nil
        guard let file = gtk_file_dialog_save_finish(dialog, result, &error) else {
            // Cancelled is reported as an error too; nothing to do either way.
            if let error { g_error_free(error) }
            return
        }
        defer { g_object_unref(UnsafeMutableRawPointer(file)) }
        guard let raw = g_file_get_path(file) else { return }
        let path = String(cString: raw)
        g_free(raw)
        if let problem = app.writeEdits(toPath: path) {
            FileHandle.standardError.write(Data("tvtv-gtk: \(problem)\n".utf8))
        } else {
            print("saved \(path)")
            app.fileURL = URL(fileURLWithPath: path)
            app.updateTitle()
        }
    }
}

@MainActor
func presentSaveAs() {
    guard let app, let window = app.window, app.coordinator.isEditing else { return }
    let dialog = gtk_file_dialog_new()
    let base = app.fileURL?.deletingPathExtension().lastPathComponent ?? "export"
    gtk_file_dialog_set_initial_name(dialog, "\(base)-edited.parquet")
    gtk_file_dialog_save(dialog, gtkCast(window, to: GtkWindow.self), nil, onSaveAsReady, nil)
}

let onEditCommit: @convention(c) (OpaquePointer?, gpointer?) -> Void = { entry, _ in
    MainActor.assumeIsolated {
        guard let app, let entry, let cell = app.editingCell else { return }
        let text = String(cString: gtk_editable_get_text(entry))
        app.coordinator.commitInlineEdit(row: cell.row, displayColumn: cell.displayColumn, text: text)
        app.editingCell = nil
        if let popover = app.editPopover {
            gtk_popover_popdown(gtkCast(popover, to: GtkPopover.self))
        }
        app.updateTitle()
        app.redraw()
    }
}

/// Double-click a cell to edit it. The first edit materialises the editable
/// table via beginEditing(); everything after that is UPDATE ... WHERE rowid.
@MainActor
func beginCellEdit(row: Int, displayColumn: Int, at point: CGPoint) {
    guard let app, let area = app.area, let columns = app.layout else { return }
    guard app.coordinator.isEditing || app.coordinator.beginEditing() else { return }
    app.attachHooks()          // beginEditing switches view -> new GridTableView

    let source = columns.sourceIndex(displayIndex: displayColumn)
    let existing: String
    if let cells = app.store?.row(at: row), source < cells.count,
       case .text(let t) = cells[source] {
        existing = t
    } else {
        existing = ""
    }

    if let old = app.editPopover {
        gtk_widget_unparent(gtkWidget(old))
        app.editPopover = nil
    }
    let entry = gtk_entry_new()
    gtk_editable_set_text(OpaquePointer(gtkWidget(entry)), existing)
    connect(UnsafeMutableRawPointer(gtkWidget(entry)), "activate",
            unsafeBitCast(onEditCommit, to: GCallback.self))
    let popover = gtk_popover_new()
    gtk_popover_set_child(gtkCast(popover, to: GtkPopover.self), gtkWidget(entry))
    gtk_widget_set_parent(gtkWidget(popover), gtkWidget(area))
    var anchor = GdkRectangle(x: Int32(point.x), y: Int32(point.y),
                              width: 1, height: Int32(rowHeight))
    gtk_popover_set_pointing_to(gtkCast(popover, to: GtkPopover.self), &anchor)
    app.editPopover = popover
    app.editEntry = entry
    app.editingCell = (row, displayColumn)
    gtk_popover_popup(gtkCast(popover, to: GtkPopover.self))
}

/// The drawing area's actual size. Until this fires the adjustments are built
/// from placeholder page sizes, which is what made the scrollbar overshoot.
let onAreaResize: @convention(c) (UnsafeMutablePointer<GtkDrawingArea>?, Int32, Int32,
                                  gpointer?) -> Void = { _, width, height, _ in
    MainActor.assumeIsolated {
        guard let app else { return }
        app.viewportWidth = Double(width)
        app.viewportHeight = Double(height)
        app.syncAdjustments()
        app.redraw()
    }
}

/// Hovering a column edge in the header shows the resize cursor -- without it
/// the 5pt drag zone is invisible and the feature may as well not exist.
let onMotion: @convention(c) (OpaquePointer?, Double, Double, gpointer?) -> Void = { _, x, y, _ in
    MainActor.assumeIsolated {
        guard let app, let area = app.area else { return }
        let overEdge = y < headerHeight && columnEdge(at: x) != nil
        guard overEdge != app.showingResizeCursor else { return }
        app.showingResizeCursor = overEdge
        gtk_widget_set_cursor_from_name(gtkWidget(area), overEdge ? "col-resize" : nil)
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
/// Flags that consume the NEXT argument. Without this, a flag's VALUE (say
/// the `1900x1230` of `--size`) is mistaken for the file path.
let valueFlags: Set<String> = [
    "--size", "--sort", "--search", "--exclude", "--move", "--sql", "--snapshot",
    "--edit", "--save-to", "--attach", "--export-csv", "--complete", "--at", "--watch", "--scroll-test",
]
let filePath: String? = {
    var index = 0
    while index < arguments.count {
        let argument = arguments[index]
        if valueFlags.contains(argument) { index += 2; continue }
        if argument.hasPrefix("--") { index += 1; continue }
        return argument
    }
    return nil
}()
// --sort <col>[:desc] applies a sort at startup (handy for tests/screenshots).
let sortArg: (index: Int, descending: Bool)? = {
    guard let i = arguments.firstIndex(of: "--sort"), i + 1 < arguments.count else { return nil }
    let parts = arguments[i + 1].split(separator: ":")
    guard let column = Int(parts.first ?? "") else { return nil }
    return (column, parts.count > 1 && parts[1].lowercased().hasPrefix("d"))
}()
// --snapshot <file.png> renders the grid straight to an image surface and
// exits. Deterministic and unoccluded, unlike grabbing the window off screen.
let snapshotPath: String? = {
    guard let i = arguments.firstIndex(of: "--snapshot"), i + 1 < arguments.count else { return nil }
    return arguments[i + 1]
}()
// --exclude <column>:<v1,v2,...> applies a quick filter at startup, which is
// what the popover does on Done. Use "(null)" to exclude NULLs.
let excludeArg: (column: String, values: Set<String>)? = {
    guard let i = arguments.firstIndex(of: "--exclude"), i + 1 < arguments.count else { return nil }
    let spec = arguments[i + 1]
    guard let colon = spec.firstIndex(of: ":") else { return nil }
    let column = String(spec[spec.startIndex..<colon])
    let values = spec[spec.index(after: colon)...].split(separator: ",").map(String.init)
    return (column, Set(values))
}()
// --move <from>:<to> reorders a column at startup (a drag cannot be scripted).
let moveArg: (from: Int, to: Int)? = {
    guard let i = arguments.firstIndex(of: "--move"), i + 1 < arguments.count else { return nil }
    let parts = arguments[i + 1].split(separator: ":")
    guard parts.count == 2, let from = Int(parts[0]), let to = Int(parts[1]) else { return nil }
    return (from, to)
}()
// --edit <row>:<sourceCol>=<value> applies a cell edit at startup, and
// --save-to <path> writes the edit table out. Together they make the edit path
// scriptable; a double-click cannot be.
let editArg: (row: Int, column: Int, value: String)? = {
    guard let i = arguments.firstIndex(of: "--edit"), i + 1 < arguments.count else { return nil }
    let spec = arguments[i + 1]
    guard let eq = spec.firstIndex(of: "="), let colon = spec.firstIndex(of: ":"), colon < eq
    else { return nil }
    guard let row = Int(spec[spec.startIndex..<colon]),
          let column = Int(spec[spec.index(after: colon)..<eq]) else { return nil }
    return (row, column, String(spec[spec.index(after: eq)...]))
}()
let saveToArg: String? = {
    guard let i = arguments.firstIndex(of: "--save-to"), i + 1 < arguments.count else { return nil }
    return arguments[i + 1]
}()
// --sql "<query>" runs a query at startup (tests/screenshots).
let sqlArg: String? = {
    guard let i = arguments.firstIndex(of: "--sql"), i + 1 < arguments.count else { return nil }
    return arguments[i + 1]
}()
// --complete "<sql>" prints the completions for the caret at end-of-text, so
// the fragment extraction and provider wiring are checkable without a popup.
let completeArg: String? = {
    guard let i = arguments.firstIndex(of: "--complete"), i + 1 < arguments.count else { return nil }
    return arguments[i + 1]
}()
// --attach <file> registers another file as a queryable view; --export-csv
// <path> writes the current view out.
let attachArg: String? = {
    guard let i = arguments.firstIndex(of: "--attach"), i + 1 < arguments.count else { return nil }
    return arguments[i + 1]
}()
let exportArg: String? = {
    guard let i = arguments.firstIndex(of: "--export-csv"), i + 1 < arguments.count else { return nil }
    return arguments[i + 1]
}()
// --size WxH sets the window size, so scroll geometry can be checked at more
// than the default.
let sizeArg: (width: Int32, height: Int32)? = {
    guard let i = arguments.firstIndex(of: "--size"), i + 1 < arguments.count else { return nil }
    let parts = arguments[i + 1].lowercased().split(separator: "x")
    guard parts.count == 2, let w = Int32(parts[0]), let h = Int32(parts[1]) else { return nil }
    return (w, h)
}()
// --at <row> scrolls to a specific row before --diag/--snapshot, so a page
// boundary can be exercised directly.
let atArg: Int? = {
    guard let i = arguments.firstIndex(of: "--at"), i + 1 < arguments.count else { return nil }
    return Int(arguments[i + 1])
}()
// --watch <seconds>: after --at, poll WITHOUT blocking the main loop and report
// how many visible rows are present each tick. Answers "does it ever catch up".
let watchArg: Int? = {
    guard let i = arguments.firstIndex(of: "--watch"), i + 1 < arguments.count else { return nil }
    return Int(arguments[i + 1])
}()
// --scroll-test <n>: jump to n pseudo-random rows 150ms apart (as scrolling
// around does), then settle and report how long the settled page takes.
let scrollTestArg: Int? = {
    guard let i = arguments.firstIndex(of: "--scroll-test"), i + 1 < arguments.count else { return nil }
    return Int(arguments[i + 1])
}()
// --diag prints scroll geometry after the viewport is real, then exits.
let wantsDiag = arguments.contains("--diag")
// --search <term> seeds the search box at startup (tests/screenshots).
let searchArg: String? = {
    guard let i = arguments.firstIndex(of: "--search"), i + 1 < arguments.count else { return nil }
    return arguments[i + 1]
}()

let db = try Database(store: .inMemory)
let conn = try db.connect()

/// Temp parquet transcoded from a .vtx input. Removed via atexit so every exit
/// path is covered -- the window's close handler, --snapshot and --headless all
/// call exit() directly.
var vortexTemporary: URL?

func removeVortexTemporary() {
    guard let temporary = vortexTemporary else { return }
    try? FileManager.default.removeItem(at: temporary)
    vortexTemporary = nil
}

struct OpenFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Same dispatch as FilePreview / tvtv-linux, so every format the CLI opens
/// works here too.
func openFile(_ conn: Connection, _ path: String) throws {
    let escaped = path.replacingOccurrences(of: "'", with: "''")
    switch URL(fileURLWithPath: path).pathExtension.lowercased() {
    case "parquet":
        try conn.execute("CREATE VIEW data AS SELECT * FROM read_parquet('\(escaped)')")
    case "csv", "tsv":
        try conn.execute("CREATE VIEW data AS SELECT * FROM read_csv('\(escaped)', auto_detect=true)")
    case "vtx", "vortex":
        // DuckDB cannot read Vortex; transcode to a temporary parquet and page
        // that, which is what the macOS app does.
        let parquet = try VortexReader.convertToParquet(URL(fileURLWithPath: path))
        vortexTemporary = parquet
        atexit { removeVortexTemporary() }
        let escapedParquet = parquet.path.replacingOccurrences(of: "'", with: "''")
        try conn.execute("CREATE VIEW data AS SELECT * FROM read_parquet('\(escapedParquet)')")
    case "duckdb", "db":
        try conn.execute("ATTACH '\(escaped)' AS src (READ_ONLY)")
        let tables = try conn.query("SELECT table_name FROM information_schema.tables "
                                    + "WHERE table_catalog = 'src' ORDER BY table_name LIMIT 1")
        guard tables.rowCount > 0, let table = tables[0].cast(to: String.self)[0] else {
            throw OpenFailure(message: "no tables in database")
        }
        let quoted = table.replacingOccurrences(of: "\"", with: "\"\"")
        try conn.execute("CREATE VIEW data AS SELECT * FROM src.\"\(quoted)\"")
    case let ext:
        throw OpenFailure(message: "unsupported file type: .\(ext) "
                          + "(parquet, csv, tsv, duckdb, db, vtx)")
    }
}

if let filePath {
    do {
        try openFile(conn, filePath)
    } catch {
        FileHandle.standardError.write(
            Data("tvtv-gtk: \(error.localizedDescription)\n".utf8))
        exit(1)
    }
} else if arguments.contains("--demo") {
    // A synthetic 100M-row fixture for paging tests. This used to be what you
    // got with NO argument, which meant launching the app bare opened the
    // slowest table it can produce -- a computed range() view re-evaluates its
    // string concatenation for every row an OFFSET skips.
    try conn.execute("""
        CREATE VIEW data AS
        SELECT i AS id, ('row_' || i) AS label,
               CASE WHEN i % 7 = 0 THEN NULL ELSE ('note_' || (i % 1000)) END AS note,
               (i * 1.5) AS score
        FROM range(100000000) AS t(i)
        """)
}

let hasInitialView = filePath != nil || arguments.contains("--demo")
let schema = hasInitialView
    ? try conn.query("SELECT * FROM data LIMIT 0")
    : nil
let columnInfos: [ColumnInfo] = schema.map { result in
    (0..<Int(result.columnCount)).map { index in
        ColumnInfo(name: result.columnName(at: DBInt(index)),
                   sourceIndex: index,
                   type: ColumnInfo.sqlTypeName(for: result[DBInt(index)].underlyingDatabaseType))
    }
} ?? []

MainActor.assumeIsolated {
    let coordinator = DataGridCoordinator(connection: conn)
    if hasInitialView {
        coordinator.switchTo(view: "data", columns: columnInfos)
    }
    app = App(coordinator: coordinator, connection: conn)
    app.attachHooks()
    if let sortArg {
        coordinator.toggleSort(columnSourceIndex: sortArg.index)      // -> ASC
        if sortArg.descending { coordinator.toggleSort(columnSourceIndex: sortArg.index) }
    }
    if hasInitialView {
        print("rows: \(coordinator.totalRowCount)  "
              + "columns: \(columnInfos.map(\.name).joined(separator: ", "))")
    }

    gtk_init()

    let window = gtk_window_new()
    app.window = window
    gtk_window_set_title(gtkCast(window, to: GtkWindow.self),
                         "TVTV \u{2014} \(coordinator.totalRowCount) rows")
    gtk_window_set_default_size(gtkCast(window, to: GtkWindow.self),
                                sizeArg?.width ?? 940, sizeArg?.height ?? 560)

    let area = gtk_drawing_area_new()
    app.area = area
    gtk_drawing_area_set_draw_func(gtkCast(area, to: GtkDrawingArea.self), drawFunc, nil, nil)
    connect(UnsafeMutableRawPointer(gtkWidget(area)), "resize",
            unsafeBitCast(onAreaResize, to: GCallback.self))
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

    let motion = gtk_event_controller_motion_new()
    connect(motion, "motion", unsafeBitCast(onMotion, to: GCallback.self))
    gtk_widget_add_controller(gtkWidget(area), asController(motion))

    let secondary = gtk_gesture_click_new()
    gtk_gesture_single_set_button(secondary, 3)          // GDK_BUTTON_SECONDARY
    connect(secondary, "pressed", unsafeBitCast(onSecondary, to: GCallback.self))
    gtk_widget_add_controller(gtkWidget(area), asController(secondary))

    let drag = gtk_gesture_drag_new()
    connect(drag, "drag-update", unsafeBitCast(onDragUpdate, to: GCallback.self))
    gtk_widget_add_controller(gtkWidget(area), asController(drag))

    let scroll = gtk_event_controller_scroll_new(GTK_EVENT_CONTROLLER_SCROLL_VERTICAL)
    connect(scroll, "scroll", unsafeBitCast(onScroll, to: GCallback.self))
    gtk_widget_add_controller(gtkWidget(area), asController(scroll))

    let keys = gtk_event_controller_key_new()
    connect(keys, "key-pressed", unsafeBitCast(onKey, to: GCallback.self))
    gtk_widget_add_controller(gtkWidget(area), asController(keys))

    // Toolbar: search entry + match counter
    let entry = gtk_entry_new()
    app.searchEntry = entry
    gtk_entry_set_placeholder_text(gtkCast(entry, to: GtkEntry.self), "Search loaded rows\u{2026}")
    gtk_widget_set_hexpand(gtkWidget(entry), 1)
    connect(UnsafeMutableRawPointer(gtkWidget(entry)), "changed",
            unsafeBitCast(onSearchChanged, to: GCallback.self))
    connect(UnsafeMutableRawPointer(gtkWidget(entry)), "activate",
            unsafeBitCast(onSearchActivate, to: GCallback.self))
    let entryKeys = gtk_event_controller_key_new()
    connect(entryKeys, "key-pressed", unsafeBitCast(onSearchKey, to: GCallback.self))
    gtk_widget_add_controller(gtkWidget(entry), asController(entryKeys))

    let status = gtk_label_new("")
    app.statusLabel = status
    gtk_widget_set_size_request(gtkWidget(status), 170, -1)

    let sql = gtk_entry_new()
    app.sqlEntry = sql
    gtk_entry_set_placeholder_text(gtkCast(sql, to: GtkEntry.self),
                                   "SQL over `data` \u{2014} Return to run, empty to reset")
    gtk_widget_set_hexpand(gtkWidget(sql), 1)
    connect(UnsafeMutableRawPointer(gtkWidget(sql)), "activate",
            unsafeBitCast(onRunQuery, to: GCallback.self))
    connect(UnsafeMutableRawPointer(gtkWidget(sql)), "changed",
            unsafeBitCast(onSQLChanged, to: GCallback.self))
    let sqlKeys = gtk_event_controller_key_new()
    connect(sqlKeys, "key-pressed", unsafeBitCast(onSQLKey, to: GCallback.self))
    gtk_widget_add_controller(gtkWidget(sql), asController(sqlKeys))

    // Toolbar buttons, matching the macOS toolbar: open, attach, reload,
    // export, edit toggle, and save (shown only while editing).
    func toolbarButton(_ label: String, _ tooltip: String,
                       _ handler: @convention(c) (OpaquePointer?, gpointer?) -> Void
    ) -> UnsafeMutablePointer<GtkWidget>? {
        let button = gtk_button_new_with_label(label)
        gtk_widget_set_tooltip_text(gtkWidget(button), tooltip)
        connect(UnsafeMutableRawPointer(gtkWidget(button)), "clicked",
                unsafeBitCast(handler, to: GCallback.self))
        return button
    }

    let openButton   = toolbarButton("Open",   "Open a file (Ctrl+O)",            onOpenClicked)
    let attachButton = toolbarButton("Attach", "Attach another file as a table",  onAttachClicked)
    let reloadButton = toolbarButton("Reload", "Re-read the current file",        onReloadClicked)
    let exportButton = toolbarButton("Export", "Export the current view to CSV (Ctrl+E)", onExportClicked)
    let editButton   = toolbarButton("Edit",   "Edit cells \u{2014} double-click a cell", onEditClicked)
    let saveButton   = toolbarButton("Save",   "Write edits back (Ctrl+S)",       onSaveClicked)
    app.editButton = editButton
    app.saveButton = saveButton

    let buttons = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4)
    for button in [openButton, attachButton, reloadButton, exportButton, editButton, saveButton] {
        gtk_box_append(gtkCast(buttons, to: GtkBox.self), gtkWidget(button))
    }

    let toolbar = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)
    gtk_widget_set_margin_top(gtkWidget(toolbar), 6)
    gtk_widget_set_margin_bottom(gtkWidget(toolbar), 6)
    gtk_widget_set_margin_start(gtkWidget(toolbar), 6)
    gtk_widget_set_margin_end(gtkWidget(toolbar), 6)
    gtk_box_append(gtkCast(toolbar, to: GtkBox.self), gtkWidget(buttons))
    gtk_box_append(gtkCast(toolbar, to: GtkBox.self), gtkWidget(entry))
    gtk_box_append(gtkCast(toolbar, to: GtkBox.self), gtkWidget(status))

    let grid = gtk_grid_new()
    let gridPtr = gtkCast(grid, to: GtkGrid.self)
    gtk_grid_attach(gridPtr, gtkWidget(area), 0, 0, 1, 1)
    let vBar = gtk_scrollbar_new(GTK_ORIENTATION_VERTICAL, vadj)
    let hBar = gtk_scrollbar_new(GTK_ORIENTATION_HORIZONTAL, hadj)
    app.vScrollbar = vBar
    app.hScrollbar = hBar
    gtk_grid_attach(gridPtr, gtkWidget(vBar), 1, 0, 1, 1)
    gtk_grid_attach(gridPtr, gtkWidget(hBar), 0, 1, 1, 1)
    gtk_widget_set_hexpand(gtkWidget(grid), 1)
    gtk_widget_set_vexpand(gtkWidget(grid), 1)
    let outer = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)
    let sqlRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)
    gtk_widget_set_margin_start(gtkWidget(sqlRow), 6)
    gtk_widget_set_margin_end(gtkWidget(sqlRow), 6)
    gtk_widget_set_margin_bottom(gtkWidget(sqlRow), 6)
    gtk_box_append(gtkCast(sqlRow, to: GtkBox.self), gtkWidget(sql))
    gtk_box_append(gtkCast(outer, to: GtkBox.self), gtkWidget(toolbar))
    gtk_box_append(gtkCast(outer, to: GtkBox.self), gtkWidget(sqlRow))
    gtk_box_append(gtkCast(outer, to: GtkBox.self), gtkWidget(grid))
    gtk_window_set_child(gtkCast(window, to: GtkWindow.self), gtkWidget(outer))
    app.fileURL = filePath.map { URL(fileURLWithPath: $0) }
    app.sourceView = "data"
    app.sourceColumns = columnInfos
    if let editArg {
        if app.coordinator.beginEditing() {
            app.attachHooks()
            // rowid lookup needs the page in memory
            app.ensure(editArg.row)
            var waited = 0
            while app.store?.row(at: editArg.row) == nil && waited < 400 {
                while g_main_context_iteration(nil, 0) != 0 {}
                usleep(5000); waited += 1
            }
            let ok = app.coordinator.applyEdit(row: editArg.row,
                                               sourceColumnIndex: editArg.column,
                                               newValue: .text(editArg.value))
            print("edit row \(editArg.row) col \(editArg.column) = "
                  + "'\(editArg.value)': \(ok ? "applied" : "REJECTED")"
                  + "  dirty=\(app.coordinator.isDirty)")
        } else {
            print("beginEditing() failed")
        }
    }
    if arguments.contains("--undo") {
        app.coordinator.undoEdit()
        print("undo applied  dirty=\(app.coordinator.isDirty)")
    }
    if let saveToArg {
        if let problem = app.writeEdits(toPath: saveToArg) {
            print("save: \(problem)")
        } else {
            print("saved to \(saveToArg)  dirty=\(app.coordinator.isDirty)")
        }
    }
    if let attachArg {
        do {
            let name = try attachFile(URL(fileURLWithPath: attachArg))
            print("attached \(attachArg) as view '\(name)'")
        } catch {
            print("attach failed: \(error.localizedDescription)")
        }
    }
    if let completeArg {
        let fragment = identifierFragment(in: completeArg, caret: completeArg.count)
        let suggestions = fragment.map {
            sqlCompletions(prefix: $0.text,
                           tables: ["data", DataGridCoordinator.queryResultView],
                           columns: app.sourceColumns.map(\.name))
        } ?? []
        print("fragment: \(fragment?.text ?? "<none>")")
        print("completions: \(suggestions.prefix(8).joined(separator: ", "))")
        exit(0)
    }
    if let sqlArg {
        gtk_editable_set_text(OpaquePointer(gtkWidget(sql)), sqlArg)
        onRunQuery(OpaquePointer(gtkWidget(sql)), nil)
    }
    if let moveArg, var columns = app.layout {
        columns.moveColumn(from: moveArg.from, to: moveArg.to)
        applyLayout(columns)
    }
    if let excludeArg {
        coordinator.setExcluded(excludeArg.values, forColumn: excludeArg.column)
        app.attachHooks()
        app.firstRow = 0                 // rows are renumbered by a filter
    }
    if let searchArg {
        gtk_editable_set_text(OpaquePointer(gtkWidget(entry)), searchArg)
    }
    app.updateStatus()
    app.updateTitle()
    app.updateToolbar()
    let onClose: @convention(c) (OpaquePointer?, gpointer?) -> gboolean = { _, _ in exit(0) }
    connect(UnsafeMutableRawPointer(gtkWidget(window)), "close-request",
            unsafeBitCast(onClose, to: GCallback.self))
    gtk_window_present(gtkCast(window, to: GtkWindow.self))
    if !hasInitialView {
        // Nothing to show: ask for a file rather than opening a blank window.
        // Deferred one turn -- presenting a dialog before the window is mapped
        // does nothing.
        gtk_label_set_text(OpaquePointer(gtkWidget(status)), "no file open")
        let openOnce: @convention(c) (gpointer?) -> gboolean = { _ in
            MainActor.assumeIsolated { presentOpen() }
            return 0
        }
        g_timeout_add(150, openOnce, nil)
    }
}

// IMPORTANT: DataGridCoordinator hops to the main actor with
// `Task { @MainActor in ... }`, which on Linux enqueues onto libdispatch's MAIN
// QUEUE. `g_main_loop_run` blocks the thread and never drains that queue, so
// applyPageLoaded/recomputeMatches would never run and pages would appear to
// load but never surface. Invert the ownership: libdispatch owns the thread and
// GTK is pumped from a main-queue timer, so both event systems make progress.
let settleTimer: @convention(c) (gpointer?) -> gboolean = { _ in
    MainActor.assumeIsolated { app?.settleTick() }
    return 1
}
g_timeout_add(50, settleTimer, nil)

let gtkPump = DispatchSource.makeTimerSource(queue: .main)
gtkPump.schedule(deadline: .now(), repeating: .milliseconds(8), leeway: .milliseconds(2))
gtkPump.setEventHandler {
    while g_main_context_iteration(nil, 0) != 0 {}
}

// Matching scans LOADED rows only, so seed the term once the first page has
// actually landed rather than at setup time.
// Matching scans LOADED rows only. Seeding the entry text already fired
// "changed" (which set the term against an empty store), so this waits for the
// first page AND for matches to actually exist before scrolling to one --
// setting `searchTerm` again would be a no-op `didSet`.
if searchArg != nil {
    let seed: @convention(c) (gpointer?) -> gboolean = { _ in
        MainActor.assumeIsolated {
            guard let app, let area = app.area, let term = searchArg else { return 0 }
            guard app.store?.row(at: 0) != nil else {
                app.ensure(0)
                return 1
            }
            if app.coordinator.searchTermLower != term.lowercased() {
                app.coordinator.searchTerm = term
            }
            guard let match = app.coordinator.currentMatch else { return 1 }
            app.scrollTo(row: match.row, height: Double(gtk_widget_get_height(area)))
            app.updateStatus()
            app.redraw()
            return 0
        }
    }
    g_timeout_add(60, seed, nil)
}

// runQuery is async, so an --export-csv issued alongside --sql must wait for
// the query to settle or it would export the file's own view instead.
if exportArg != nil {
    let run: @convention(c) (gpointer?) -> gboolean = { _ in
        MainActor.assumeIsolated {
            guard let app, let path = exportArg else { return 0 }
            guard app.store?.row(at: 0) != nil else { app.ensure(0); return 1 }
            if let problem = exportCSV(to: path) {
                print(problem)
            } else {
                print("exported \(app.currentViewName) to \(path)")
            }
            return 0
        }
    }
    g_timeout_add(70, run, nil)
}

if scrollTestArg != nil {
    let tick: @convention(c) (gpointer?) -> gboolean = { _ in
        MainActor.assumeIsolated {
            guard let app, app.viewportHeight > 0, let store = app.store else { return 1 }
            let span = app.visibleRowCount(height: app.viewportHeight) + 1
            let jumps = scrollTestArg ?? 0
            if step < jumps {
                seed = (seed &* 1103515245 &+ 12345) & 0x7fffffff
                let target = seed % max(1, store.totalRowCount - span)
                app.firstRow = target
                gtk_adjustment_set_value(app.vadj, Double(target))
                app.redraw()
                print("jump \(step + 1)/\(jumps) -> row \(target)")
            } else {
                // Do NOT request pages here -- let the settle timer do it, so
                // this measures the real path.
                let upper = min(app.firstRow + span, store.totalRowCount)
                let present = (app.firstRow..<upper).filter { store.row(at: $0) != nil }.count
                let settled = (step - jumps) * 150
                print("settled +\(settled)ms  row=\(app.firstRow)  present=\(present)/\(upper - app.firstRow)"
                      + "  loadedPages=\(store.loadedRowRanges().count)")
                if present == upper - app.firstRow || settled > 25000 { exit(0) }
            }
            fflush(stdout)
            step += 1
            return 1
        }
    }
    g_timeout_add(150, tick, nil)
}

if watchArg != nil {
    let tick: @convention(c) (gpointer?) -> gboolean = { _ in
        MainActor.assumeIsolated {
            // Re-read app.store every tick: the coordinator replaces the
            // GridTableView (and its RowStore) on rebuild, so a captured one
            // goes stale and would look permanently empty.
            guard let app, app.viewportHeight > 0, let store = app.store else { return 1 }
            if elapsed == 0, let atArg {
                app.firstRow = atArg
                gtk_adjustment_set_value(app.vadj, Double(atArg))
            }
            let span = app.visibleRowCount(height: app.viewportHeight) + 1
            let upper = min(app.firstRow + span, store.totalRowCount)
            app.ensureVisible(first: app.firstRow, last: upper)
            let present = (app.firstRow..<upper).filter { store.row(at: $0) != nil }.count
            print("t=\(elapsed * 100)ms  firstRow=\(app.firstRow)  present=\(present)/\(upper - app.firstRow)"
                  + "  loadedPages=\(store.loadedRowRanges().count)"
                  + "  store=\(UInt(bitPattern: ObjectIdentifier(store)) % 10000)")
            fflush(stdout)
            elapsed += 1
            if elapsed > (watchArg ?? 0) * 10 { exit(0) }
            return 1
        }
    }
    g_timeout_add(100, tick, nil)
}

if wantsDiag {
    let probe: @convention(c) (gpointer?) -> gboolean = { _ in
        MainActor.assumeIsolated {
            guard let app, app.viewportHeight > 0, let store = app.store else { return 1 }
            let report: (String) -> Void = { label in
                let value = gtk_adjustment_get_value(app.vadj)
                let upper = gtk_adjustment_get_upper(app.vadj)
                let page = gtk_adjustment_get_page_size(app.vadj)
                // Recompute rather than trusting drawnRows, which is only
                // refreshed by an actual draw.
                let span = app.visibleRowCount(height: app.viewportHeight) + 1
                let lastDrawn = min(app.firstRow + span, store.totalRowCount) - 1
                print("\(label): value=\(Int(value)) upper=\(Int(upper)) page=\(Int(page))"
                      + "  firstRow=\(app.firstRow) drawn=\(app.drawnRows)"
                      + " lastRow=\(lastDrawn) of \(store.totalRowCount - 1)")
            }
            if let atArg {
                app.firstRow = atArg
                gtk_adjustment_set_value(app.vadj, Double(atArg))
                while g_main_context_iteration(nil, 0) != 0 {}
                let span = app.visibleRowCount(height: app.viewportHeight) + 1
                let upper = min(app.firstRow + span, store.totalRowCount)
                // Page loads are async; pump the loop until they land.
                var waited = 0
                var missing: [Int] = []
                repeat {
                    app.ensureVisible(first: app.firstRow, last: upper)
                    while g_main_context_iteration(nil, 0) != 0 {}
                    usleep(20000)
                    waited += 1
                    missing = (app.firstRow..<upper).filter { store.row(at: $0) == nil }
                } while !missing.isEmpty && waited < 600
                print("at row \(atArg): rows present=\(span - missing.count)/\(span)"
                      + "  missing=\(missing.count)")
            }
            if let columns = app.layout {
                // Where the resize zones are, versus the drawn column edges.
                var report: [String] = []
                for display in 0..<columns.columnCount {
                    let edge = Double(columns.xPosition(displayIndex: display)
                                      + columns.displayWidths[display]) - app.scrollX
                    let hit = columnEdge(at: edge)
                    let hitInside = columnEdge(at: edge - 2)
                    let miss = columnEdge(at: edge - 20)
                    report.append("col\(display) edge@\(Int(edge))"
                                  + " hit=\(hit.map(String.init) ?? "-")"
                                  + " hit-2=\(hitInside.map(String.init) ?? "-")"
                                  + " miss-20=\(miss.map(String.init) ?? "-")")
                }
                print("resize zones: " + report.joined(separator: " | "))
            }
            print("viewport: \(Int(app.viewportWidth))x\(Int(app.viewportHeight))"
                  + "  visibleRows=\(app.visibleRowCount(height: app.viewportHeight))")
            report("top     ")
            // Drag the scrollbar fully to the bottom, as a user would.
            gtk_adjustment_set_value(app.vadj, gtk_adjustment_get_upper(app.vadj))
            while g_main_context_iteration(nil, 0) != 0 {}
            app.ensure(app.firstRow)
            report("bottom  ")
            let h = gtk_adjustment_get_upper(app.hadj)
            print("hadj: upper=\(Int(h)) page=\(Int(gtk_adjustment_get_page_size(app.hadj)))"
                  + "  contentWidth=\(Int(app.layout?.totalContentWidth ?? 0))")
            exit(0)
        }
    }
    g_timeout_add(120, probe, nil)
}

if snapshotPath != nil {
    let shoot: @convention(c) (gpointer?) -> gboolean = { _ in
        MainActor.assumeIsolated {
            guard let app, let path = snapshotPath else { return 0 }
            // Wait for data, and for matches when a search was requested.
            guard app.store?.row(at: 0) != nil else { app.ensure(0); return 1 }
            if !app.coordinator.searchTermLower.isEmpty,
               app.coordinator.currentMatch == nil { return 1 }

            let w: Int32 = 900, h: Int32 = 520
            // Don't race the --search seed timer: centre the match here.
            if let match = app.coordinator.currentMatch {
                app.scrollTo(row: match.row, height: Double(h))
            }
            let surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, w, h)
            let cr = cairo_create(surface)
            drawFunc(nil, cr, w, h, nil)
            cairo_destroy(cr)
            cairo_surface_write_to_png(surface, path)
            cairo_surface_destroy(surface)
            let order = (0..<(app.layout?.columnCount ?? 0)).map {
                app.names[app.layout!.sourceIndex(displayIndex: $0)]
            }
            print("column order: \(order.joined(separator: ", "))")
            print("rows now: \(app.store?.totalRowCount ?? -1)"
                  + "  filtered columns: \(app.coordinator.headerView?.filteredColumns.sorted() ?? [])")
            print("wrote \(path)  firstRow=\(app.firstRow) "
                  + "matches=\(app.coordinator.matchCount) "
                  + "current=\(app.coordinator.currentMatch.map { "row \($0.row) col \($0.col)" } ?? "-")")
            exit(0)
        }
    }
    g_timeout_add(80, shoot, nil)
}

if headless {
    // Two separate scripts: --search exercises matching, otherwise scroll+sort.
    // They must not be mixed -- a sort rebuilds the RowStore, which discards
    // loaded pages and therefore every match computed against them.
    let probe: @convention(c) (gpointer?) -> gboolean = { _ in
        MainActor.assumeIsolated {
            ticks += 1
            guard let app, let area = app.area else { return 0 }
            // Hard cap: a sort over 100M rows is a real DuckDB ORDER BY and can
            // take a while, but the check must never hang.
            if ticks > 400 {
                print("timed out waiting for the store (ticks=\(ticks))")
                exit(1)
            }
            let h = Double(gtk_widget_get_height(area))
            let searching = !app.coordinator.searchTermLower.isEmpty

            if searching {
                switch ticks {
                case 3:
                    print("matches: \(app.coordinator.matchCount)"
                          + ", position \(app.coordinator.currentMatchPosition.map(String.init) ?? "-")"
                          + ", current row \(app.coordinator.currentMatch.map { String($0.row) } ?? "-")")
                    print("matching columns: \(app.coordinator.matchingColumnIndices.sorted())")
                case 4:
                    advanceMatch(previous: false)
                    print("next     -> row \(app.coordinator.currentMatch.map { String($0.row) } ?? "-")")
                case 5:
                    advanceMatch(previous: true)
                    print("previous -> row \(app.coordinator.currentMatch.map { String($0.row) } ?? "-")")
                    print("firstRow after scroll-to-match: \(app.firstRow)")
                    exit(0)
                default: break
                }
                return 1
            }

            switch ticks {
            case 2:
                app.syncAdjustments()
                app.scrollBy(rows: max(0, (app.store?.totalRowCount ?? 0) - 40), height: h)
                print("scrolled to firstRow=\(app.firstRow), drew \(app.drawnRows) rows")
            case 4:
                app.coordinator.toggleSort(columnSourceIndex: 0)
                app.coordinator.toggleSort(columnSourceIndex: 0)
                app.attachHooks()
                app.firstRow = 0
                app.syncAdjustments()
                app.redraw()
            case 6...:
                // The rebuilt store pages in asynchronously; wait for row 0.
                guard app.store?.row(at: 0) != nil else {
                    app.ensure(0)
                    return 1
                }
                let indicator = app.sortIndicator
                let top = app.store?.row(at: 0).map { cells in
                    cells.map { c -> String in
                        if case .text(let t) = c { return t } else { return "NULL" }
                    }.joined(separator: " | ")
                } ?? "<none>"
                print("sort indicator: \(indicator.map { "col \($0.sourceIndex) " + ($0.ascending ? "ASC" : "DESC") } ?? "none")")
                print("top row after sort: \(top)")
                exit(0)
            default: break
            }
            return 1
        }
    }
    g_timeout_add(150, probe, nil)
}

gtkPump.resume()
dispatchMain()
