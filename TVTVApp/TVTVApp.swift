import SwiftUI
import TVTVCore

@main
struct TVTVApp: App {
    /// Receives Finder / `open <file>` opens and hands them to `OpenRouter`.
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // One window per file, each with its own `AppModel` (see
        // `DocumentWindow`). The scene value is the open file's URL. File
        // opens from outside the app go through `AppDelegate` →
        // `OpenRouter`; re-opening an open file focuses its window.
        WindowGroup(for: URL.self) { $url in
            DocumentWindow(url: $url)
        }
        // Never let SwiftUI create a window for an outside open; it would
        // be an extra empty one. `AppDelegate` → `OpenRouter` places files.
        .handlesExternalEvents(matching: [])
        .commands {
            FileCommands()
            WindowCommands()
            SaveCommands()
        }
    }
}

/// File ▸ Open…: into the front window if it is empty, else a new window.
private struct FileCommands: Commands {
    @FocusedValue(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        // Commands are built at launch, before any window: hand the router
        // its way to open windows, so a launch from Finder (which brings no
        // window of its own) can open one.
        let _ = OpenRouter.shared.openWindow = openWindow
        CommandGroup(replacing: .newItem) {
            Button("Open…") {
                guard let url = AppModel.runOpenPanel() else { return }
                OpenRouter.shared.open(url, preferring: model)
            }
            .keyboardShortcut("o", modifiers: .command)
        }
    }
}

/// Edit-menu commands that act on the front window's model.
private struct WindowCommands: Commands {
    @FocusedValue(AppModel.self) private var model

    var body: some Commands {
        // ⌘F "Find": focuses the toolbar's search field (search-UX
        // Task 1). Placed in its own group after Edit's text-editing
        // commands (Copy/Paste/Select All, etc.) — the conventional Mac
        // home for Find — rather than folded into `.newItem`, so it
        // reads as its own "Find" menu item and works regardless of
        // whether the SQL editor panel is open (it only needs
        // `model.hasData`, which the search field's own toolbar presence
        // already requires). `AppModel.focusSearch()` just bumps
        // `focusSearchToken`; `ContentView`'s `@FocusState` bridge (see
        // that property's doc) does the rest.
        CommandGroup(after: .textEditing) {
            Button("Find") { model?.focusSearch() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(model?.hasData != true)
            Button("Go to Row…") { model?.showGoToRow = true }
                .keyboardShortcut("g", modifiers: [.command, .option])
                .disabled((model?.coordinator.totalRowCount ?? 0) == 0)
        }
        // ⌥⌘C next to Edit ▸ Copy: copy the selected grid rows with a
        // header line of column names. Plain ⌘C is the standard Copy
        // item, which reaches `GridTableView.copy(_:)` via the responder
        // chain; this one is sent the same way.
        CommandGroup(after: .pasteboard) {
            Button("Copy with Headers") {
                NSApp.sendAction(#selector(GridTableView.copyWithHeaders(_:)), to: nil, from: nil)
            }
            .keyboardShortcut("c", modifiers: [.command, .option])
            .disabled((model?.coordinator.selectedRowCount ?? 0) == 0)
        }
        // ⌘Z undoes the last cell edit while editing.
        CommandGroup(replacing: .undoRedo) {
            Button("Undo") { model?.undoCellEdit() }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(model?.coordinator.isEditing != true)
        }
    }
}

/// Observe file/editing state in a Commands body so menu availability updates
/// when a file opens or the toolbar toggles editing.
private struct SaveCommands: Commands {
    @FocusedValue(AppModel.self) private var model

    var body: some Commands {
        // This group also contains the system's Close command. Insert our
        // save commands without replacing the existing File menu entries.
        CommandGroup(after: .saveItem) {
            Button("Save") { model?.save() }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(model?.coordinator.isEditing != true)
            Button("Save As…") { model?.saveAs() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(model?.hasData != true)
        }
    }
}
