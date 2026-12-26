// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "NameSearch",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(name: "NameSearch", path: "Sources/NameSearch")
    ]
)
