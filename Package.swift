// swift-tools-version: 5.8
import PackageDescription

let package = Package(
    name: "SyncCore",
    platforms: [.macOS(.v13), .iOS(.v16)],
    targets: [
        .target(name: "SyncCore", path: "QNAPSync/Core",
                swiftSettings: [.unsafeFlags(["-strict-concurrency=complete", "-warnings-as-errors"])]),
        .testTarget(name: "SyncCoreTests", dependencies: ["SyncCore"], path: "Tests")
    ]
)
