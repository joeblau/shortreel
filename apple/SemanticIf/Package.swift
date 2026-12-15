// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SemanticIf",
    platforms: [.macOS(.v15)],
    products: [.library(name: "SemanticIf", targets: ["SemanticIf"])],
    targets: [
        .target(name: "SemanticIf"),
        .testTarget(name: "SemanticIfTests", dependencies: ["SemanticIf"], resources: [.copy("Fixtures")]),
    ]
)
