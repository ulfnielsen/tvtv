// swift-tools-version: 6.0
import PackageDescription

// Linux build of TVTVCore. `Sources/TVTVCore` is a SYMLINK to the real
// Packages/TVTVCore sources -- there is no second copy to keep in sync. The
// AppKit view layer is excluded here and stood in for by LinuxViewShim.swift
// (which is itself `#if !canImport(AppKit)`, so it is inert on macOS).
//
// The DuckDB dependency is a locally patched checkout produced by
// scripts/bootstrap.sh; see patches/duckdb-swift-linux.patch for why.
//
// Swift 5 language mode matches the app's SWIFT_VERSION in project.yml.
let package = Package(
    name: "TVTVCoreLinux",
    products: [
        .library(name: "TVTVCore", targets: ["TVTVCore"]),
        .executable(name: "tvtv-linux", targets: ["tvtv-linux"]),
        .executable(name: "tvtv-gtk", targets: ["tvtv-gtk"]),
    ],
    dependencies: [
        .package(path: ".build-deps/duckdb-swift-linux")
    ],
    targets: [
        .target(
            name: "TVTVCore",
            dependencies: ["CTvtvVortex", .product(name: "DuckDB", package: "duckdb-swift-linux")],
            exclude: [
                // AppKit view layer -- to be replaced by the GTK4 port.
                "DataGrid.swift",
                "GrayRowView.swift",
                "GridContainerView.swift",
                "GridTableHeaderView.swift",
                "GridTableView.swift",
                "MinimapOverlayView.swift",
                "QuickFilterPopover.swift",
                "RowContentView.swift",
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .systemLibrary(name: "CGtk", path: "Sources/CGtk", pkgConfig: "gtk4"),
        // C declarations for the tvtv-vortex Rust staticlib. Symbols are
        // resolved when the executables link (see linkerSettings below).
        .target(name: "CTvtvVortex"),
        .executableTarget(
            name: "tvtv-linux",
            dependencies: ["TVTVCore", .product(name: "DuckDB", package: "duckdb-swift-linux")],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                // ELF counterpart of project.yml's Mach-O `-force_load`: keep
                // every object from the staticlib so the tvtv_vortex_* symbols
                // survive, and link the Rust runtime's dependencies.
                .unsafeFlags([
                    "-L", "../rust/tvtv-vortex/target/release",
                    "-Xlinker", "--whole-archive",
                    "-ltvtv_vortex",
                    "-Xlinker", "--no-whole-archive",
                ])
            ],
        ),
        .executableTarget(
            name: "tvtv-gtk",
            dependencies: ["TVTVCore", "CGtk", .product(name: "DuckDB", package: "duckdb-swift-linux")],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                // ELF counterpart of project.yml's Mach-O `-force_load`: keep
                // every object from the staticlib so the tvtv_vortex_* symbols
                // survive, and link the Rust runtime's dependencies.
                .unsafeFlags([
                    "-L", "../rust/tvtv-vortex/target/release",
                    "-Xlinker", "--whole-archive",
                    "-ltvtv_vortex",
                    "-Xlinker", "--no-whole-archive",
                ])
            ],
        ),
        .testTarget(
            name: "TVTVCoreTests",
            dependencies: ["TVTVCore"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                // ELF counterpart of project.yml's Mach-O `-force_load`: keep
                // every object from the staticlib so the tvtv_vortex_* symbols
                // survive, and link the Rust runtime's dependencies.
                .unsafeFlags([
                    "-L", "../rust/tvtv-vortex/target/release",
                    "-Xlinker", "--whole-archive",
                    "-ltvtv_vortex",
                    "-Xlinker", "--no-whole-archive",
                ])
            ],
        ),
    ]
)
