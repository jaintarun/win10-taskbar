// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Win10Taskbar",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Win10Taskbar", targets: ["Win10Taskbar"])
    ],
    targets: [
        .target(
            name: "Win10TaskbarCore",
            path: "Sources/Win10TaskbarCore",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .executableTarget(
            name: "Win10Taskbar",
            dependencies: ["Win10TaskbarCore"],
            path: "Sources/Win10TaskbarApp"
        ),
        .testTarget(
            name: "Win10TaskbarTests",
            dependencies: ["Win10TaskbarCore"],
            path: "Tests/Win10TaskbarTests"
        )
    ]
)
