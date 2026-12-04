// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "BiliTV",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(path: "../DanmuTV/Packages/BiliKit"),
    ],
    targets: [
        .executableTarget(
            name: "BiliTV",
            dependencies: ["BiliKit"],
            path: "Sources/BiliTV"
        ),
    ]
)
