// swift-tools-version:6.3
import PackageDescription

let package = Package(
    name: "LuxoGeneratedConsumer",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(path: "../../..")
    ],
    targets: [
        .executableTarget(
            name: "LuxoGeneratedConsumer",
            dependencies: [
                .product(name: "LuxoClient", package: "luxo-swift")
            ],
            exclude: ["LuxoSelection.json"]
        )
    ]
)
