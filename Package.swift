// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MakeRunner",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "MakeRunner",
            path: "Sources/MakeRunner"
        )
    ]
)
