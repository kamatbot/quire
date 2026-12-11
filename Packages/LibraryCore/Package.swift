// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LibraryCore",
    platforms: [.macOS("26.0")],
    products: [.library(name: "LibraryCore", targets: ["LibraryCore"])],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.12.1"),
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", from: "0.9.21"),
    ],
    targets: [
        .target(
            name: "LibraryCore",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift"), "ZIPFoundation"]
        ),
        .testTarget(name: "LibraryCoreTests", dependencies: ["LibraryCore", "ZIPFoundation"], resources: [.copy("Resources")]),
    ],
    swiftLanguageModes: [.v6]
)
