// swift-tools-version: 6.0

import Foundation
import PackageDescription

// The static library is built by cargo into the workspace's target directory, which is found from
// this file's own location because swift may be invoked from anywhere. There is no safe setting for
// a library search path, so this is the one unsafe flag in the package; it costs nothing here
// because a path dependency may carry them and this package is never resolved from a registry.
let workspace = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
// The release profile, which is what test.sh and the extension's build both produce. Without the
// engine's source the library is the published one under engine/, and its header is copied beside
// the module map by tools/fetch-engine.sh.
let hasSource = FileManager.default.fileExists(atPath: workspace.appendingPathComponent("crates").path)
#if arch(arm64)
let published = "engine/aarch64-apple-darwin"
#else
let published = "engine/x86_64-apple-darwin"
#endif
let staticLibrary = workspace.appendingPathComponent(hasSource ? "target/release" : published).path

let package = Package(
    name: "NTFSVolume",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "NTFSVolume", targets: ["NTFSVolume"])
    ],
    targets: [
        .systemLibrary(name: "CNTFS", path: "Sources/CNTFS"),
        .target(
            name: "NTFSVolume",
            dependencies: ["CNTFS"],
            linkerSettings: [
                .unsafeFlags(["-L\(staticLibrary)"]),
                .linkedLibrary("ntfs_ffi"),
                .linkedFramework("Security"),
            ]
        ),
        // The tests reach the C module directly, to assert that what this package restates of the
        // header still says what the header says.
        .testTarget(name: "NTFSVolumeTests", dependencies: ["NTFSVolume", "CNTFS"]),
    ]
)
