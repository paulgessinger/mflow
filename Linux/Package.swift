// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MFlowLinux",
    dependencies: [.package(name: "MFlowCore", path: "..")],
    targets: [
        .systemLibrary(name: "CGtk", pkgConfig: "libadwaita-1 webkitgtk-6.0 libsecret-1 glycin-gtk4-2 gtk4-x11 x11"),
        // Conversation state and formatting, without any interface code.
        .target(name: "MFlowChat", dependencies: ["MFlowCore"]),
        .testTarget(name: "MFlowChatTests", dependencies: ["MFlowChat", "MFlowCore"]),
        .executableTarget(
            name: "MFlowLinux",
            dependencies: ["CGtk", "MFlowChat", "MFlowCore"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
    ]
)
