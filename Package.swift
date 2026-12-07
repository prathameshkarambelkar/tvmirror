// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "TVMirror",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "TVMirror", targets: ["TVMirror"]),
        .executable(name: "tvmirror-cli", targets: ["tvmirror-cli"]),
    ],
    targets: [
        .target(name: "MirrorCore"),
        .executableTarget(name: "TVMirror", dependencies: ["MirrorCore"]),
        .executableTarget(name: "tvmirror-cli", dependencies: ["MirrorCore"]),
    ]
)
