// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PaperDesk",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/attaswift/BigInt.git", exact: "5.7.0")
    ],
    targets: [
        .executableTarget(name: "PaperDesk", dependencies: ["BigInt"]),
        .testTarget(name: "PaperDeskTests", dependencies: ["PaperDesk"])
    ],
    swiftLanguageModes: [.v5]
)
