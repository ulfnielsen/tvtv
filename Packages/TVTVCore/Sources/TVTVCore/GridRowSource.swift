import Foundation

/// A display cell: formatted text or SQL NULL.
public enum Cell: Equatable {
    case null
    case text(String)
}

/// The data needed by the AppKit renderer. A paged source can return `nil`
/// for a row that has not loaded yet; an in-memory preview has no page loads.
public protocol GridRowSource: AnyObject {
    var columns: [String] { get }
    var totalRowCount: Int { get }
    func row(at index: Int) -> [Cell]?
    func rows(at indexes: IndexSet) -> [[Cell]]

    /// Installs the source's single page callback, delivered off the main
    /// thread. The app coordinator can take ownership of the same slot.
    var onPageLoaded: ((Range<Int>) -> Void)? { get set }
}

public extension GridRowSource {
    var onPageLoaded: ((Range<Int>) -> Void)? {
        get { nil }
        set {} // No page notifications for an already-loaded row source.
    }
}
