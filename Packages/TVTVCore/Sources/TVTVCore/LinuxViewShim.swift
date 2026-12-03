#if !canImport(AppKit)
import Foundation
import Observation

// Linux port scaffold. The AppKit view layer has no Linux equivalent and is
// slated for a GTK4 rewrite; these stand-ins carry the exact API surface
// DataGridCoordinator consumes, so the 1,300-line coordinator compiles and is
// exercised unchanged. The pure geometry functions are copied VERBATIM from
// the AppKit originals -- the tests below are therefore testing the real math,
// not a reimplementation of it.

public typealias NSRect = CGRect
public typealias NSPoint = CGPoint
public typealias NSSize = CGSize

@MainActor
public final class GridTableView {
    public static let rowHeight: CGFloat = 20.0
    public static let intercellSpacingHeight: CGFloat = 2.0
    public static let horizontalOverscan: CGFloat = 300.0
    public static let minimapDebounce: TimeInterval = 0.03

    public var columnLayout: ColumnLayout
    public var onVisibleRowsChanged: ((_ first: Int, _ last: Int) -> Void)?
    public var searchTermLower: String = ""
    public var searchColumnIndex: Int?
    public var currentMatch: (row: Int, col: Int)?
    public var editingEnabled: Bool = false
    public var onCommitEdit: ((_ row: Int, _ displayColumn: Int, _ newText: String) -> Void)?

    /// Exposed so a Linux front end can read rows; the AppKit GridTableView
    /// owns its store the same way.
    public let rowStore: RowStore

    public init(rowStore: RowStore, columnLayout: ColumnLayout) {
        self.rowStore = rowStore
        self.columnLayout = columnLayout
    }

    /// Set by the front end; the coordinator calls `reloadVisible()` after a
    /// page lands or matches are recomputed, which is a repaint request.
    public var onReloadVisible: (() -> Void)?
    public var onScrollToColumn: ((Int) -> Void)?
    public var onScrollToRow: ((Int) -> Void)?
    public var onFocus: (() -> Void)?
    public var onSelectionChanged: ((Int) -> Void)?
    public var firstVisibleDisplayRow: Int = 0
    public private(set) var selectedRowIndexes = IndexSet()
    public private(set) var selectedRowIndex: Int?

    public func reloadVisible() { onReloadVisible?() }
    public func scrollToColumn(_ displayIndex: Int) { onScrollToColumn?(displayIndex) }
    public func scrollToRow(_ row: Int) { onScrollToRow?(row) }
    public func restoreTopRowOnLayout(_ row: Int) {
        firstVisibleDisplayRow = row
    }
    func focusTable() { onFocus?() }

    public func selectRows(_ rows: IndexSet) {
        let valid = rows.intersection(IndexSet(integersIn: 0..<rowStore.totalRowCount))
        setSelection(valid, current: valid.last)
        if let current = selectedRowIndex { scrollToRow(current) }
    }

    public func setSelection(_ rows: IndexSet, current: Int?) {
        selectedRowIndexes = rows
        selectedRowIndex = current
        onSelectionChanged?(rows.count)
        reloadVisible()
    }

    // --- verbatim from GridTableView.swift ---
    public static func minimapFraction(
        contentSize: CGSize,
        visibleRect: CGRect
    ) -> (fx: CGFloat, fy: CGFloat, fw: CGFloat, fh: CGFloat)? {
        guard contentSize.width > 0, contentSize.height > 0 else { return nil }
        return (
            fx: visibleRect.minX / contentSize.width,
            fy: visibleRect.minY / contentSize.height,
            fw: visibleRect.width / contentSize.width,
            fh: visibleRect.height / contentSize.height
        )
    }

    public static func drawWindow(
        visibleMinX: CGFloat,
        visibleMaxX: CGFloat,
        totalWidth: CGFloat,
        overscan: CGFloat = horizontalOverscan
    ) -> ClosedRange<CGFloat> {
        let lo = max(0, visibleMinX - overscan)
        let hi = min(totalWidth, visibleMaxX + overscan)
        return lo...max(lo, hi)
    }
}

@MainActor
public final class GridTableHeaderView {
    public static let dragThreshold: CGFloat = 3.0
    public static let resizeHitZone: CGFloat = 5.0
    public static let sortGlyphZoneWidth: CGFloat = 14.0
    public static let filterGlyphZoneWidth: CGFloat = 14.0
    public static let leadingGutterWidth: CGFloat = sortGlyphZoneWidth + filterGlyphZoneWidth
    /// Breathing room between the trailing (filter) glyph and the label.
    public static let labelLeadingGap: CGFloat = 8.0

    // --- verbatim from GridTableHeaderView.swift ---
    public static func sortGlyphZoneX(columnLeft: CGFloat) -> (left: CGFloat, right: CGFloat) {
        (columnLeft, columnLeft + sortGlyphZoneWidth)
    }

    public static func filterGlyphZoneX(columnLeft: CGFloat) -> (left: CGFloat, right: CGFloat) {
        let left = columnLeft + (leadingGutterWidth - filterGlyphZoneWidth)
        return (left, left + filterGlyphZoneWidth)
    }

    public static func labelTextX(columnLeft: CGFloat) -> CGFloat {
        columnLeft + leadingGutterWidth + labelLeadingGap
    }

    public var columnLayout: ColumnLayout
    public var columnNames: [String]
    public var columnTypes: [String]
    public var columnLabels: [Int: String]
    public var onColumnsReordered: (([Int]) -> Void)?
    public var onColumnResized: ((Int, CGFloat) -> Void)?
    public var onColumnTapped: ((_ displayIndex: Int) -> Void)?
    public var onColumnFilterRequested: ((_ displayIndex: Int, _ frame: NSRect) -> Void)?
    public var sortIndicator: (sourceIndex: Int, ascending: Bool)?
    public var filteredColumns: Set<Int> = []
    public var searchedColumns: Set<Int> = []

    public init(columnLayout: ColumnLayout, columnNames: [String] = [], columnTypes: [String] = [],
                columnLabels: [Int: String] = [:]) {
        self.columnLayout = columnLayout
        self.columnNames = columnNames
        self.columnTypes = columnTypes
        self.columnLabels = columnLabels
    }
}

@MainActor
public final class MinimapOverlayView {
    public static let size = CGSize(width: 140, height: 90)
    public static let containerMargin: CGFloat = 24
    public static let minimumIndicatorDimension: CGFloat = 4
    public static let areaInset: CGFloat = 3

    public var onJump: ((_ fx: CGFloat, _ fy: CGFloat) -> Void)?
    public private(set) var frame: CGRect
    public private(set) var viewport: (fx: CGFloat, fy: CGFloat, fw: CGFloat, fh: CGFloat)?

    public init(frame frameRect: NSRect) { self.frame = frameRect }

    public func updateViewport(fx: CGFloat, fy: CGFloat, fw: CGFloat, fh: CGFloat) {
        viewport = (fx, fy, fw, fh)
    }

    // --- verbatim from MinimapOverlayView.swift ---
    public static func indicatorFrame(
        area: CGRect, fx: CGFloat, fy: CGFloat, fw: CGFloat, fh: CGFloat
    ) -> CGRect {
        let w = max(minimumIndicatorDimension, area.width * fw)
        let h = max(minimumIndicatorDimension, area.height * fh)
        let px = min(area.minX + fx * area.width, area.maxX - w)
        let py = min(area.minY + fy * area.height, area.maxY - h)
        return CGRect(x: px, y: py, width: w, height: h)
    }

    public var bounds: CGRect { CGRect(origin: .zero, size: frame.size) }

    // --- verbatim from MinimapOverlayView.swift ---
    public func hitTest(_ point: NSPoint) -> MinimapOverlayView? {
        bounds.contains(point) ? self : nil
    }

    func fractions(at point: NSPoint) -> (x: CGFloat, y: CGFloat) {
        let area = bounds.insetBy(dx: Self.areaInset, dy: Self.areaInset)
        let fx = area.width > 0 ? min(1, max(0, (point.x - area.minX) / area.width)) : 0
        let fy = area.height > 0 ? min(1, max(0, (point.y - area.minY) / area.height)) : 0
        return (fx, fy)
    }
}

@MainActor
@Observable
final class DistinctValuesLoader {
    var values: [String]?
    init(values: [String]? = nil) { self.values = values }
}
extension MinimapOverlayView: Equatable {
    public static func == (lhs: MinimapOverlayView, rhs: MinimapOverlayView) -> Bool { lhs === rhs }
}
#endif
