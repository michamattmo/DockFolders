// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "DockFolders",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "DockFolders", path: "Sources/DockFolders")
    ]
)
