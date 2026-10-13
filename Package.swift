// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Rokuga",
    platforms: [.macOS("14.2")],
    targets: [
        .executableTarget(name: "Rokuga", path: "Sources/Rokuga")
    ]
)
