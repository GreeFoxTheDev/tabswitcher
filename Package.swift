// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "TabSwitcher",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "TabSwitcherCore", targets: ["TabSwitcherCore"]),
        .library(name: "TabSwitcherWindowKit", targets: ["TabSwitcherWindowKit"]),
        .executable(name: "TabSwitcher", targets: ["TabSwitcher"]),
        .executable(name: "AXProbe", targets: ["AXProbe"])
    ],
    targets: [
        .target(
            name: "TabSwitcherCore",
            path: "Sources/TabSwitcherCore"
        ),
        .target(
            name: "TabSwitcherWindowKit",
            dependencies: ["TabSwitcherCore"],
            path: "Sources/TabSwitcherWindowKit",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices")
            ]
        ),
        .executableTarget(
            name: "TabSwitcher",
            dependencies: ["TabSwitcherCore", "TabSwitcherWindowKit"],
            path: "Sources/TabSwitcher",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("SwiftUI")
            ]
        ),
        .executableTarget(
            name: "AXProbe",
            dependencies: ["TabSwitcherCore", "TabSwitcherWindowKit"],
            path: "Sources/AXProbe"
        ),
        .testTarget(
            name: "TabSwitcherCoreTests",
            dependencies: ["TabSwitcherCore", "TabSwitcherWindowKit"],
            path: "Tests/TabSwitcherCoreTests"
        )
    ]
)
