// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Scanner",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Scanner", path: "Sources/Scanner"),
        .testTarget(name: "ScannerTests", dependencies: ["Scanner"], path: "Tests/ScannerTests"),
    ]
)
