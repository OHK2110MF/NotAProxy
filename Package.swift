// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "LightBrowser",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "LightBrowser", targets: ["LightBrowser"]),
        .library(name: "LightBrowserCore", targets: ["LightBrowserCore"])
    ],
    targets: [
        // Pure logic + the Network.framework tunnelling engine. No UI.
        .target(
            name: "LightBrowserCore",
            path: "Sources/LightBrowserCore"
        ),
        // SwiftUI + WebKit application shell.
        .executableTarget(
            name: "LightBrowser",
            dependencies: ["LightBrowserCore"],
            path: "Sources/LightBrowser"
        ),
        .testTarget(
            name: "LightBrowserCoreTests",
            dependencies: ["LightBrowserCore"],
            path: "Tests/LightBrowserCoreTests"
        ),
        // Real WKWebView page loads through the engine. Needs network access.
        .testTarget(
            name: "WebKitIntegrationTests",
            dependencies: ["LightBrowserCore"],
            path: "Tests/WebKitIntegrationTests"
        )
    ]
)
