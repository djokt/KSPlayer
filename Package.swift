// swift-tools-version:5.9
import Foundation
import PackageDescription

let package = Package(
    name: "KSPlayer",
    defaultLocalization: "en",
    platforms: [.macOS(.v10_15), .macCatalyst(.v13), .iOS(.v13), .tvOS(.v13),
                .visionOS(.v1)],
    products: [
        // Products define the executables and libraries produced by a package, and make them visible to other packages.
        .library(
            name: "KSPlayer",
            // todo clang: warning: using sysroot for 'iPhoneSimulator' but targeting 'MacOSX' [-Wincompatible-sysroot]
//            type: .dynamic,
            targets: ["KSPlayer"]
        ),
    ],
    targets: [
        // Targets are the basic building blocks of a package. A target can define a module or a test suite.
        .target(
            name: "KSPlayer",
            dependencies: [
                .product(name: "FFmpegKit", package: "FFmpegKit"),
//                .product(name: "Libass", package: "FFmpegKit"),
//                .product(name: "Libmpv", package: "FFmpegKit"),
                "DisplayCriteria",
            ],
            resources: [.process("Metal/Shaders.metal")],
            swiftSettings: [
                .enableExperimentalFeature("StrictConcurrency"),
            ]
        ),
        .target(
            name: "DisplayCriteria"
        ),
        .testTarget(
            name: "KSPlayerTests",
            dependencies: ["KSPlayer"],
            resources: [.process("Resources")]
        ),
    ]
)

package.dependencies += [
    .package(url: "https://github.com/kingslay/FFmpegKit.git", from: "6.1.3"),
]

// MARK: - Dolby Vision (libdovi)
//
// libdovi is built from its Rust sources by `Scripts/build_libdovi.sh`, which
// produces `Frameworks/libdovi.xcframework`. When that xcframework is present
// it is linked into KSPlayer automatically, enabling Dolby Vision RPU parsing
// and display management. When it is absent the package still builds normally;
// the Dolby Vision code paths are guarded by `#if canImport(libdovi)`.
let libdoviXCFramework = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appendingPathComponent("Frameworks/libdovi.xcframework")
if FileManager.default.fileExists(atPath: libdoviXCFramework.path) {
    package.targets.append(
        .binaryTarget(name: "libdovi", path: "Frameworks/libdovi.xcframework")
    )
    if let ksPlayer = package.targets.first(where: { $0.name == "KSPlayer" }) {
        ksPlayer.dependencies.append("libdovi")
    }
}
