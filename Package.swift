// swift-tools-version: 6.3
import PackageDescription

let package = Package(
    name: "freebuff2api_swiftUI",
    platforms: [
        .macOS(.v26),
    ],
    products: [
        .library(
            name: "FreebuffCore",
            targets: ["FreebuffCore"]
        ),
        .executable(
            name: "Freebuff2API",
            targets: ["Freebuff2API"]
        ),
    ],
    targets: [
        .target(
            name: "FreebuffCore"
        ),
        .executableTarget(
            name: "Freebuff2API",
            dependencies: ["FreebuffCore"]
        ),
        .testTarget(
            name: "FreebuffCoreTests",
            dependencies: ["FreebuffCore"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
