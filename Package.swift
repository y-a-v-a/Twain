// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Twain",
    platforms: [
        .macOS(.v15)
    ],
    dependencies: [
        .package(url: "https://github.com/y-a-v-a/textual", revision: "1b54b88fc9e34cecd6cb75985e086cc2844283ee"),
        .package(url: "https://github.com/lukilabs/beautiful-mermaid-swift", exact: "1.0.4")
    ],
    targets: [
        // Theme + Textual styles, shared between the app and the Quick Look
        // extension so previews render exactly like the app.
        .target(
            name: "TwainRendering",
            dependencies: [
                .product(name: "Textual", package: "textual"),
                .product(name: "BeautifulMermaid", package: "beautiful-mermaid-swift")
            ],
            path: "Sources/TwainRendering"
        ),
        .executableTarget(
            name: "Twain",
            dependencies: [
                "TwainRendering",
                .product(name: "Textual", package: "textual")
            ],
            path: "Sources/Twain"
        ),
        // Quick Look preview extension. Built as a plain executable; the appex
        // entry point is Foundation's NSExtensionMain, swapped in at link
        // time — build.sh assembles it into Twain.app/Contents/PlugIns.
        .executableTarget(
            name: "TwainQuickLook",
            dependencies: [
                "TwainRendering",
                .product(name: "Textual", package: "textual")
            ],
            path: "Sources/TwainQuickLook",
            linkerSettings: [
                .linkedFramework("Quartz"),
                .unsafeFlags(["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain"])
            ]
        ),
        .testTarget(
            name: "TwainTests",
            dependencies: ["Twain", "TwainRendering"],
            path: "Tests/TwainTests"
        )
    ]
)
