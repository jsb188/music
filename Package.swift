// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Music",
    platforms: [.macOS(.v15)],
    products: [.library(name: "MusicCore", targets: ["MusicCore"]), .executable(name: "Music", targets: ["MusicApp"])],
    targets: [
        .systemLibrary(name: "CSQLite", pkgConfig: "sqlite3"),
        .target(name: "MusicCore", dependencies: ["CSQLite"]),
        .executableTarget(name: "MusicApp", dependencies: ["MusicCore"]),
        .testTarget(name: "MusicCoreTests", dependencies: ["MusicCore"], resources: [.copy("Fixtures")])
    ],
    swiftLanguageModes: [.v5]
)
