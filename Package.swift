// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MakeRunner",
    platforms: [.macOS(.v13)],
    targets: [
        // Запуск процесса в псевдотерминале (forkpty нельзя вызвать из Swift).
        .target(
            name: "CPTY",
            path: "Sources/CPTY"
        ),
        // Разбор Makefile, базы make и вывода терминала, запуск процессов. Без SwiftUI: покрыто тестами.
        .target(
            name: "MakeRunnerCore",
            dependencies: ["CPTY"],
            path: "Sources/MakeRunnerCore"
        ),
        // Приложение: окна, запуски, настройки.
        .executableTarget(
            name: "MakeRunner",
            dependencies: ["MakeRunnerCore"],
            path: "Sources/MakeRunner"
        ),
        .testTarget(
            name: "MakeRunnerCoreTests",
            dependencies: ["MakeRunnerCore"],
            path: "Tests/MakeRunnerCoreTests"
        ),
        .testTarget(
            name: "MakeRunnerTests",
            dependencies: ["MakeRunner", "MakeRunnerCore"],
            path: "Tests/MakeRunnerTests"
        ),
    ]
)
