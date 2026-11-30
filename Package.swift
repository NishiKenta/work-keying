// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WorkKeying",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "WorkKeying", targets: ["WorkKeying"]),
        .library(name: "WorkKeyingCore", targets: ["WorkKeyingCore"]),
    ],
    targets: [
        // UI に依存しない純粋ロジック（テスト対象）
        .target(name: "WorkKeyingCore"),
        // AppKit / SwiftUI / Carbon を使うメニューバーアプリ本体
        .executableTarget(
            name: "WorkKeying",
            dependencies: ["WorkKeyingCore"],
            linkerSettings: [.linkedFramework("Carbon")]
        ),
        .testTarget(name: "WorkKeyingCoreTests", dependencies: ["WorkKeyingCore"]),
    ],
    swiftLanguageModes: [.v5]
)
