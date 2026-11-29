/// The Metal-library build of a scene's node-material package, put next to the scene by the
/// `TrideMaterials` build-tool plugin (iOS) or `TrideMaterialsMacOS` (macOS).
///
/// ## Public API
/// - `PrecompiledMaterials.package(for:in:)` — the precompiled package for the bytes a `.trd` holds, or `nil`.
/// - `PrecompiledMaterials.url(for:in:)` — where that file is, on any platform (tests, diagnostics).
///
/// ## Non-obvious constraints
/// - Keyed by the sha256 of the package bytes as the `.trd` holds them (`tride-metal-<hex>.filamat`;
///   on macOS `tride-metal-macos-<hex>.filamat`, `macosx` libraries): the scene file stays as authored;
///   one structure shared by several scenes is one file. macOS reads only its own key: an iPhone
///   library is no Mac's (Apple silicon happens to load one, checked 11-29; an Intel Mac is not
///   known to).
/// - The plugin writes the files into the bundle of the target it is applied to: the app's
///   (`Bundle.main`) or a package target's (`Bundle.module`, the target's resource bundle). The scene's
///   own bundle (`TrideKitScene(trdBytes:bundle:)`) is asked first, then `Bundle.main`.
/// - Only where the bridge draws with Metal libraries (`FilamentBridge.loadsMetalLibraries`: an
///   iPhone, an Apple-silicon Mac). The simulator and an x86_64 Mac compile the package's Metal
///   source (an x86_64 Mac compiles it), so the side file is not read there.
/// - Without the plugin (or for a scene the app downloads) nothing is found and Filament compiles the
///   source on first use, as before.

import CryptoKit
import Foundation
#if canImport(TrideKitFilamentBridge)
import TrideKitFilamentBridge
#endif

enum PrecompiledMaterials {
    /// Where the plugin's side files are looked for: the scene's bundle, then the app's; once each.
    static func bundles(scene: Bundle?) -> [Bundle] {
        guard let scene, scene.bundleURL != Bundle.main.bundleURL else { return [.main] }
        return [scene, .main]
    }

    /// The side files' prefix this platform reads (the plugin's `MetalLibraryPlatform.prefix`).
    #if os(macOS)
    static let prefix = "tride-metal-macos-"
    #else
    static let prefix = "tride-metal-"
    #endif

    /// The first of `bundles` holding the precompiled build of `package`, on any platform.
    static func url(for package: Data, in bundles: [Bundle]) -> URL? {
        let key = SHA256.hash(data: package).map { String(format: "%02x", $0) }.joined()
        for bundle in bundles {
            if let url = bundle.url(forResource: "\(prefix)\(key)", withExtension: "filamat") { return url }
        }
        return nil
    }

    /// `throws` only when a precompiled file exists but cannot be read.
    static func package(for package: Data, in bundles: [Bundle]) throws -> Data? {
        #if canImport(TrideKitFilamentBridge)
        guard FilamentBridge.loadsMetalLibraries else { return nil }
        #endif
        guard let url = url(for: package, in: bundles) else { return nil }
        return try Data(contentsOf: url)
    }
}
