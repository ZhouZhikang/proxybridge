// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ProxyBridge",
    platforms: [.macOS(.v12)],
    products: [
        .executable(name: "ProxyBridge", targets: ["ProxyBridge"])
    ],
    targets: [
        .executableTarget(
            name: "ProxyBridge",
            path: "Sources/ProxyBridge"
        )
    ]
)
