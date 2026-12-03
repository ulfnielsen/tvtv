import AppKit
import SwiftUI

/// SwiftUI bridge for the AppKit grid and header owned by the coordinator.
/// `GridContainerView` also hosts these views directly in Quick Look.
public struct DataGrid: NSViewRepresentable {
    private let coordinator: DataGridCoordinator

    // Reading these in the enclosing body's render registers the observation
    // that reconciles the hosted instances after a switch or page load.
    private let generation: Int
    private let dataVersion: Int

    public init(coordinator: DataGridCoordinator) {
        self.coordinator = coordinator
        self.generation = coordinator.switchGeneration
        self.dataVersion = coordinator.dataVersion
    }

    public func makeNSView(context: Context) -> GridContainerView {
        let container = GridContainerView()
        container.install(header: coordinator.headerView, grid: coordinator.gridView)
        return container
    }

    public func updateNSView(_ container: GridContainerView, context: Context) {
        _ = (generation, dataVersion)
        container.install(header: coordinator.headerView, grid: coordinator.gridView)
    }
}
