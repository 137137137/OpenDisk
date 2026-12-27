// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OpenDisk",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "OpenDisk",
            path: "OpenDisk",
            exclude: [
                "App/MoveToApplications.swift",
                "App/OpenDiskApp.swift",
                "App/SoftwareUpdater.swift",
                "Resources",
                "Services/Scanning/CatalogScanner.swift",
                "Services/Scanning/SystemInterop/SearchFS.swift",
            ]
        ),
        .testTarget(name: "OpenDiskTests", dependencies: ["OpenDisk"], path: "OpenDiskTests"),
        .testTarget(name: "OpenDiskBenchmarks", dependencies: ["OpenDisk"], path: "OpenDiskBenchmarks"),
    ]
)
