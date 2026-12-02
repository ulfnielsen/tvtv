import AppKit

/// AppKit container that stacks a header (fixed height, top) over a grid
/// (fills the rest) and syncs the header's horizontal scroll to the grid.
public final class GridContainerView: NSView {

    /// Default height for a header without column-label subtitles.
    public static let headerHeight: CGFloat = 28

    private var header: NSView?
    private var grid: NSView?
    private weak var gridClip: NSClipView?

    public override var isFlipped: Bool { true } // origin top-left: header on top

    /// Reconcile the installed header/grid with the coordinator's current
    /// instances. Idempotent: passing the same instances is a no-op beyond a
    /// relayout, so `updateNSView` can call it freely.
    public func install(header newHeader: NSView?, grid newGrid: NSView?) {
        if newHeader !== header {
            header?.removeFromSuperview()
            header = newHeader
            if let newHeader { addSubview(newHeader) }
        }
        if newGrid !== grid {
            grid?.removeFromSuperview()
            grid = newGrid
            if let newGrid { addSubview(newGrid) }
            observeGridScroll()
        }
        needsLayout = true
    }

    /// Find the grid's internal `NSScrollView` clip view and observe its bounds
    /// so we can mirror horizontal scroll onto the header.
    private func observeGridScroll() {
        if let clip = gridClip {
            NotificationCenter.default.removeObserver(
                self, name: NSView.boundsDidChangeNotification, object: clip)
            gridClip = nil
        }
        guard let scrollView = grid?.subviews.compactMap({ $0 as? NSScrollView }).first else { return }
        let clip = scrollView.contentView
        clip.postsBoundsChangedNotifications = true
        gridClip = clip
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(gridClipBoundsChanged(_:)),
            name: NSView.boundsDidChangeNotification,
            object: clip
        )
    }

    @objc private func gridClipBoundsChanged(_ note: Notification) {
        syncHeaderScroll()
    }

    /// Shift the header's coordinate system so its column drawing tracks the
    /// grid's horizontal scroll offset.
    private func syncHeaderScroll() {
        guard let header else { return }
        var b = header.bounds
        let offsetX = gridClip?.bounds.origin.x ?? 0
        if b.origin.x != offsetX {
            b.origin.x = offsetX
            header.bounds = b
            header.needsDisplay = true
        }
        (header as? GridTableHeaderView)?.updateLabelToolTips()
    }

    public override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let headerH = (header as? GridTableHeaderView)?.preferredHeight ?? Self.headerHeight
        // Header keeps a viewport-width frame; its content is scrolled by
        // shifting its bounds origin (see syncHeaderScroll), so setting the
        // frame here resets only the size — re-sync afterwards.
        header?.frame = NSRect(x: 0, y: 0, width: w, height: headerH)
        grid?.frame = NSRect(x: 0, y: headerH, width: w, height: max(0, h - headerH))
        syncHeaderScroll()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }
}
