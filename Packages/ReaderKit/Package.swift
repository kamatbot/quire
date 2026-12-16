// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ReaderKit",
    platforms: [.macOS(.v26)],
    products: [.library(name: "ReaderKit", targets: ["ReaderKit"])],
    dependencies: [
        .package(path: "../LibraryCore"),
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", from: "0.9.21"),
        // Phonon on-device TTS (natural Read Aloud voice). Pinned: NaturalVoice downloads the model zip of this exact release.
        .package(url: "https://github.com/gradium-ai/xn-ptts.git", exact: "0.8.5"),
    ],
    targets: [
        .target(
            name: "ReaderKit",
            dependencies: ["LibraryCore", "ZIPFoundation", .product(name: "ptts", package: "xn-ptts")],
            resources: [.copy("reader.js"), .copy("Fonts"), .copy("Papers")]
        ),
        .testTarget(name: "ReaderKitTests", dependencies: ["ReaderKit", "LibraryCore", "ZIPFoundation"]),
    ],
    swiftLanguageModes: [.v6]
)
