// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Folio",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "FolioCore", targets: ["FolioCore"]),
        .library(name: "FolioDesignSystem", targets: ["FolioDesignSystem"]),
        .library(name: "FolioTransfer", targets: ["FolioTransfer"]),
        .library(name: "FolioBrowserViews", targets: ["FolioBrowserViews"]),
        .library(name: "FolioTerminalAndSystem", targets: ["FolioTerminalAndSystem"]),
        .executable(name: "FolioApp", targets: ["FolioApp"])
    ],
    dependencies: [],
    targets: [
        .target(
            name: "FolioCore",
            dependencies: [],
            path: "Sources/FolioCore"
        ),
        .target(
            name: "FolioDesignSystem",
            dependencies: ["FolioCore"],
            path: "Sources/FolioDesignSystem"
        ),
        .target(
            name: "FolioTransfer",
            dependencies: ["FolioCore"],
            path: "Sources/FolioTransfer"
        ),
        .target(
            name: "FolioBrowserViews",
            dependencies: ["FolioCore", "FolioDesignSystem", "FolioTransfer", "FolioTerminalAndSystem"],
            path: "Sources/FolioBrowserViews"
        ),
        .target(
            name: "FolioTerminalAndSystem",
            dependencies: ["FolioCore", "FolioDesignSystem"],
            path: "Sources/FolioTerminalAndSystem"
        ),
        .executableTarget(
            name: "FolioApp",
            dependencies: [
                "FolioCore",
                "FolioDesignSystem",
                "FolioTransfer",
                "FolioBrowserViews",
                "FolioTerminalAndSystem"
            ],
            path: "Sources/FolioApp"
        ),
        .testTarget(
            name: "FolioCoreTests",
            dependencies: ["FolioCore"],
            path: "Tests/FolioCoreTests"
        ),
        .testTarget(
            name: "FolioTransferTests",
            dependencies: ["FolioCore", "FolioTransfer"],
            path: "Tests/FolioTransferTests"
        ),
        .testTarget(
            name: "FolioTerminalAndSystemTests",
            dependencies: ["FolioCore", "FolioTerminalAndSystem"],
            path: "Tests/FolioTerminalAndSystemTests"
        ),
        .testTarget(
            name: "FolioBrowserViewsTests",
            dependencies: ["FolioCore", "FolioBrowserViews", "FolioTerminalAndSystem"],
            path: "Tests/FolioBrowserViewsTests"
        ),
        .testTarget(
            name: "FolioAppTests",
            dependencies: ["FolioCore", "FolioTransfer", "FolioApp"],
            path: "Tests/FolioAppTests"
        )
    ]
)
