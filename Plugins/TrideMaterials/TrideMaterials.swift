/// TrideMaterials — a build-tool plugin that precompiles the node-material packages of the app's
/// `.trd` scenes into Metal libraries on the developer's Mac, so an iPhone's first run loads them
/// instead of compiling Metal source.
///
/// Public API: apply the plugin to the target that bundles the `.trd` files — the app target (Xcode:
/// Build Phases → Run Build Tool Plug-ins → TrideMaterials) or a Swift package target holding them as
/// resources (`plugins: [.plugin(name: "TrideMaterials", package: "tride-ios")]`; the scene is then
/// loaded with `TrideKitScene(trdBytes:bundle: .module)`).
///
/// Non-obvious constraints:
///   - Output = side files `tride-metal-<sha256>.filamat` at the root of that target's bundle
///     (`Bundle.main`, or the package target's `Bundle.module`), keyed by the sha256 of the package
///     bytes as the `.trd` holds them; the `.trd` itself is not touched. TrideKit looks the key up on a
///     device; the simulator keeps the package's Metal source (it cannot load iphoneos libraries).
///   - A prebuild command runs on every build: packages whose key is already built are skipped, keys no
///     scene uses any more are removed.
///   - The build itself is `MetalLibraries` (shared with `TrideMaterialsMacOS`, the macOS app's plugin).
import Foundation
import PackagePlugin

@main
struct TrideMaterials: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        guard let module = target.sourceModule else { return [] }
        let scenes = MetalLibraries.scenes(in: module.sourceFiles.map(\.path))
        return MetalLibraries.commands(
            scenes: scenes, work: context.pluginWorkDirectory, matedit: try context.tool(named: "matedit").path)
    }
}

#if canImport(XcodeProjectPlugin)
import XcodeProjectPlugin

extension TrideMaterials: XcodeBuildToolPlugin {
    func createBuildCommands(context: XcodePluginContext, target: XcodeTarget) throws -> [Command] {
        let scenes = MetalLibraries.scenes(in: target.inputFiles.map(\.path))
        return MetalLibraries.commands(
            scenes: scenes, work: context.pluginWorkDirectory, matedit: try context.tool(named: "matedit").path)
    }
}
#endif
