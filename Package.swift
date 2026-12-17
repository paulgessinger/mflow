// swift-tools-version: 6.0
import PackageDescription

#if os(Linux)
let coreDependencies: [Target.Dependency] = ["CCurl"]
let platformTargets: [Target] = [
    .systemLibrary(name: "CCurl", pkgConfig: "libcurl"),
]
#else
let coreDependencies: [Target.Dependency] = []
let platformTargets: [Target] = []
#endif

let package = Package(
    name: "MFlowCore",
    platforms: [.macOS(.v14)],
    products: [.library(name: "MFlowCore", targets: ["MFlowCore"])],
    targets: platformTargets + [
        .target(name: "MFlowCore", dependencies: coreDependencies),
        .testTarget(name: "MFlowCoreTests", dependencies: ["MFlowCore"]),
    ]
)
