// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ReTerminalStreamDeck",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(
            name: "ReTerminalStreamDeck",
            targets: ["ReTerminalStreamDeck"]
        )
    ],
    targets: [
        .target(
            name: "StreamDeckCore",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ImageIO"),
                .linkedFramework("IOKit"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .executableTarget(
            name: "ReTerminalStreamDeck",
            dependencies: ["StreamDeckCore"],
            resources: [
                .copy("Resources/AppIcon.icns"),
                .copy("Resources/AppIcon.png")
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("UserNotifications")
            ]
        ),
        .testTarget(
            name: "ReTerminalStreamDeckTests",
            dependencies: ["StreamDeckCore"]
        )
    ]
)
