// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Win10FileManager",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "Win10FileManager",
            path: "Sources/Win10FileManager",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Quartz"),
                .linkedFramework("QuickLookThumbnailing"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("IOKit"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("Security"),
            ]
        )
    ]
)
