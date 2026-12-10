// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "tandemclip",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
        .package(url: "https://github.com/getsentry/sentry-cocoa", exact: "8.58.4")
    ],
    targets: [
        .executableTarget(
            name: "tandemclip",
            dependencies: [
                .product(name: "Sparkle", package: "Sparkle"),
                .product(name: "Sentry", package: "sentry-cocoa")
            ],
            path: "Sources/tandemclip",
            linkerSettings: [
                // Find Sparkle.framework inside the packaged .app at runtime.
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
            ]
        ),
        .testTarget(
            name: "tandemclipTests",
            dependencies: [
                "tandemclip",
                .product(name: "Sentry", package: "sentry-cocoa")
            ]
        )
    ]
)
