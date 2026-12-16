import AppKit
import SwiftUI

/// One TVTV window: owns its own `AppModel` (own DuckDB connection and grid),
/// so several files can be open side by side.
///
/// `url` is the window's scene value (`WindowGroup(for: URL.self)`): how
/// `OpenRouter` hands a new window its file via `openWindow(value:)`, kept in
/// step with whatever file the window shows later. (SwiftUI does not restore
/// it across relaunches — tested on macOS 27 — so windows come back empty,
/// as the single-window app did.)
struct DocumentWindow: View {
    @Binding var url: URL?
    @State private var model = AppModel()

    var body: some View {
        ContentView(model: model)
            .background(WindowAccessor { OpenRouter.shared.attach($0, to: model) })
            .focusedSceneValue(model)
            .onAppear {
                if let url, model.currentFileURL == nil {
                    model.open(url: url)
                }
            }
            .onChange(of: model.currentFileURL) { _, new in
                if let new, new != url { url = new }
            }
    }
}

/// Decides which window a file opens in.
///
/// Policy: a file that is already open → bring its window forward; otherwise
/// the requesting window if it is still empty, then any empty window (e.g.
/// the untouched window a plain launch shows); otherwise a new window.
@MainActor
final class OpenRouter {
    static let shared = OpenRouter()

    /// Set by `FileCommands` at launch (Commands exist before any window).
    var openWindow: OpenWindowAction?

    private struct Entry {
        weak var model: AppModel?
        weak var window: NSWindow?
    }
    private var entries: [Entry] = []

    /// Opens that arrived before any window existed (launch via Finder).
    private var pending: [URL] = []

    /// Window closed (not merely `onDisappear`, which SwiftUI also fires
    /// transiently during launch): forget the model and drop its temp files.
    private func windowWillClose(_ window: NSWindow) {
        guard let i = entries.firstIndex(where: { $0.window === window }) else { return }
        entries[i].model?.close()
        entries.remove(at: i)
    }

    /// Called on every update of a window's content, so it always pairs
    /// the window with the model SwiftUI actually kept (the first body pass
    /// can see a throwaway `@State` initial value). Drains opens that arrived
    /// before any window existed.
    func attach(_ window: NSWindow, to model: AppModel) {
        prune()
        if let i = entries.firstIndex(where: { $0.window === window }) {
            entries[i].model = model
        } else {
            entries.append(Entry(model: model, window: window))
            NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self] note in
                guard let window = note.object as? NSWindow else { return }
                MainActor.assumeIsolated { self?.windowWillClose(window) }
            }
        }
        let queued = pending
        pending.removeAll()
        for url in queued { open(url) }
    }

    func open(_ url: URL, preferring preferred: AppModel? = nil) {
        prune()
        let target = url.standardizedFileURL
        if let existing = entries.first(where: { $0.model?.currentFileURL?.standardizedFileURL == target }) {
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        if let preferred, !preferred.hasData {
            preferred.open(url: url)
            return
        }
        if let empty = entries.first(where: { $0.model?.hasData == false }), let model = empty.model {
            model.open(url: url)
            empty.window?.makeKeyAndOrderFront(nil)
            return
        }
        if let openWindow {
            openWindow(value: url)
        } else {
            pending.append(url)
        }
    }

    private func prune() {
        entries.removeAll { $0.model == nil || $0.window == nil }
    }
}

/// Finder / `open <file>` / Dock drops. The scene opts out of outside events
/// (`.handlesExternalEvents(matching: [])` in `TVTVApp`) — otherwise SwiftUI
/// adds an extra empty window per open — so they arrive here and
/// `OpenRouter` places them.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            for url in urls { OpenRouter.shared.open(url) }
        }
    }
}

/// Reports the `NSWindow` hosting a SwiftUI view, so `OpenRouter` can bring
/// a window forward.
private struct WindowAccessor: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> AccessorView { AccessorView(onWindow: onWindow) }
    func updateNSView(_ nsView: AccessorView, context: Context) {
        nsView.onWindow = onWindow
        if let window = nsView.window { onWindow(window) }
    }

    final class AccessorView: NSView {
        var onWindow: (NSWindow) -> Void
        init(onWindow: @escaping (NSWindow) -> Void) {
            self.onWindow = onWindow
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow(window) }
        }
    }
}

