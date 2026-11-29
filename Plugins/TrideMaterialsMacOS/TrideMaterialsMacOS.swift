/// TrideMaterialsMacOS — the macOS app's TrideMaterials: precompiles the node-material
/// packages of the target's `.trd` scenes into `macosx` Metal libraries at the app's build, so a
/// Mac's first run loads them instead of compiling Metal source.
///
/// Public API: apply it to the macOS target that bundles the `.trd` files (Xcode: Build Phases → Run
/// Build Tool Plug-ins → TrideMaterialsMacOS), as `TrideMaterials` is applied to an iOS one.
///
/// Non-obvious constraints:
///   - Output = side files `tride-metal-macos-<sha256>.filamat` at the root of the target's bundle,
///     the key TrideKit looks up on macOS (`PrecompiledMaterials`); the `.trd` is not touched.
///   - A plugin cannot tell the build's platform, hence a plugin of its own: a target built for
///     both iOS and macOS applies both and carries both sets.
///   - The build is `MetalLibraries` (a link to the iOS plugin's file: one script for both).
///   - Apple-silicon Macs read them; an Intel Mac (x86_64) compiles the packages' Metal source
///     instead (`FilamentBridge.loadsMetalLibraries`).
import Foundation
import PackagePlugin

@main
struct TrideMaterialsMacOS: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        guard let module = target.sourceModule else { return [] }
        let scenes = MetalLibraries.scenes(in: module.sourceFiles.map(\.path))
        return MetalLibraries.commands(
            scenes: scenes, work: context.pluginWorkDirectory, matedit: try context.tool(named: "matedit").path,
            platform: .macOS)
    }
}

#if canImport(XcodeProjectPlugin)
import XcodeProjectPlugin

extension TrideMaterialsMacOS: XcodeBuildToolPlugin {
    func createBuildCommands(context: XcodePluginContext, target: XcodeTarget) throws -> [Command] {
        let scenes = MetalLibraries.scenes(in: target.inputFiles.map(\.path))
        return MetalLibraries.commands(
            scenes: scenes, work: context.pluginWorkDirectory, matedit: try context.tool(named: "matedit").path,
            platform: .macOS)
    }
}
#endif
