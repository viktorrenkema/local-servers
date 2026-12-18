// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LocalServers",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "LocalServers", resources: [.copy("Logos")]),
        .testTarget(name: "ServerTests", dependencies: ["LocalServers"])
    ]
)
