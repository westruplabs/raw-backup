// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "RawBackup",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "RawBackup", path: "Sources/RawBackup")
    ]
)
