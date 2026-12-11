// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ReaderKit",
    platforms: [.macOS(.v26)],
    products: [.library(name: "ReaderKit", targets: ["ReaderKit"])],
    dependencies: [
        .package(path: "../LibraryCore"),
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", from: "0.9.21"),
    ],
    targets: [
        .target(
            name: "ReaderKit",
            dependencies: ["LibraryCore"],
            resources: [.copy("reader.js"), .copy("Fonts"), .copy("Papers")]
        ),
        .testTarget(name: "ReaderKitTests", dependencies: ["ReaderKit", "LibraryCore", "ZIPFoundation"]),
    ],
    swiftLanguageModes: [.v6]
)
