// swift-tools-version:5.10
/// TrideKit — plays Tride scenes (`.trd`) in an iOS or macOS app: the Tride runtime (`TrideCore`, a
/// binary xcframework), the Filament renderer (a binary xcframework) and a SwiftUI view over them.
///
/// ## Public API
/// - `TrideKit` — `TrideKitScene` (load a `.trd`, bindings, triggers, events, play / pause, which
///   runtime build — `buildInfo`) and `FilamentMetalView` (the SwiftUI view that draws it).
/// - `TrideCore` — the runtime's own types (`TrideValue`, `TrideBindingDescriptor`, …).
/// - `TrideMaterials` / `TrideMaterialsMacOS` — build-tool plugins for the iOS / macOS app target that
///   bundles `.trd` scenes: their materials ship as precompiled Metal libraries, so the first run does
///   not compile them.
///
/// ## Non-obvious constraints
/// - Generated from the Tride repository (`SNAPSHOT.md`): do not edit it here — the next release
///   replaces it.
/// - iOS 17+, arm64 only (device and Apple-silicon simulator). macOS 14+, universal (arm64 and x86_64):
///   the same view (`TrideSceneView`, AppKit underneath); Intel GPUs are not tested.
/// - No unsafe flags: the ObjC++ bridge to Filament ships compiled (`TrideKitFilamentBridge`), so the
///   package can be added by URL. Its materials ride in TrideKit's resources.

import PackageDescription

let package = Package(
    name: "TrideKit",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "TrideKit", targets: ["TrideKit"]),
        .library(name: "TrideCore", targets: ["TrideCore"]),
        .plugin(name: "TrideMaterials", targets: ["TrideMaterials"]),
        .plugin(name: "TrideMaterialsMacOS", targets: ["TrideMaterialsMacOS"]),
    ],
    targets: [
        // The Tride runtime (Rust), built for iOS, the iOS simulator and macOS (arm64 and x86_64).
        .binaryTarget(
            name: "trideFFI",
            url: "https://github.com/trideapp/tride-ios/releases/download/v0.22.1/TrideCoreFFI.xcframework.zip",
            checksum: "0dd23ff6cc91ff1a28f05d4b4080fce47e74267b013b9c5f8eac3f7c2a67e88c"
        ),
        // Google Filament (Apache-2.0), built from Google's source of the pinned release, its
        // libraries merged into one per platform.
        .binaryTarget(
            name: "Filament",
            url: "https://github.com/trideapp/tride-ios/releases/download/v0.22.1/Filament.xcframework.zip",
            checksum: "dcbe169af9a25f30a6f31c76faeb0acffd6b5c8596f560d4b2c230e5470ccb33"
        ),
        // The thin ObjC++ bridge to Filament, compiled with `-fno-rtti` like Filament itself.
        .binaryTarget(
            name: "TrideKitFilamentBridge",
            url: "https://github.com/trideapp/tride-ios/releases/download/v0.22.1/TrideKitFilamentBridge.xcframework.zip",
            checksum: "4870bf1127082a9adb3aee36e1f17e4d9a5837ddbe8b06052f1598911dcf5c89"
        ),
        // Filament's `matedit` (Google's official release of the same version, Apache-2.0) for the
        // TrideMaterials plugin.
        .binaryTarget(
            name: "matedit",
            url: "https://github.com/trideapp/tride-ios/releases/download/v0.22.1/matedit.artifactbundle.zip",
            checksum: "0e38fb9aa0d7a152e467f24c379e01045184e5a77ba677330e83e85075346c91"
        ),
        // Precompiles the materials of the app's `.trd` scenes into Metal libraries at the app's build:
        // one plugin per platform (a plugin cannot tell which platform it builds for).
        .plugin(name: "TrideMaterials", capability: .buildTool(), dependencies: ["matedit"]),
        .plugin(name: "TrideMaterialsMacOS", capability: .buildTool(), dependencies: ["matedit"]),
        // Swift bindings of the runtime (uniffi output).
        .target(
            name: "TrideCore",
            dependencies: ["trideFFI"],
            path: "Sources/TrideCore"
        ),
        .target(
            name: "TrideKit",
            dependencies: [
                "TrideCore",
                .target(name: "TrideKitFilamentBridge", condition: .when(platforms: [.iOS, .macOS])),
                .target(name: "Filament", condition: .when(platforms: [.iOS, .macOS])),
            ],
            path: "Sources/TrideKit",
            // `.process` lays the bridge's materials at the bundle's root, where it looks them up.
            resources: [.copy("Resources/ibl"), .process("Resources/Materials")],
            linkerSettings: [
                .linkedLibrary("c++"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ImageIO"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Foundation"),
                .linkedFramework("UIKit", .when(platforms: [.iOS])),
                // Filament's GL backend and its macOS platform layer.
                .linkedFramework("AppKit", .when(platforms: [.macOS])),
                .linkedFramework("IOKit", .when(platforms: [.macOS])),
                .linkedFramework("IOSurface", .when(platforms: [.macOS])),
                .linkedFramework("OpenGL", .when(platforms: [.macOS])),
            ]
        ),
    ]
)
