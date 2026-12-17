// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "WindowSwitcher",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "WindowSwitcher", targets: ["WindowSwitcher"])],
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.9.6")],
    targets: [
        .executableTarget(name: "WindowSwitcher", dependencies: [.product(name: "Sparkle", package: "Sparkle")]),
        .testTarget(name: "WindowSwitcherTests", dependencies: ["WindowSwitcher"])
    ],
    swiftLanguageVersions: [.v5]
)
