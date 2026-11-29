/// The build of Metal libraries both TrideMaterials plugins run: the `.trd` scenes of a target, the
/// prebuild command, and its script. Shared by `TrideMaterials` (iOS) and `TrideMaterialsMacOS`
/// (`Plugins/TrideMaterialsMacOS/MetalLibraries.swift` is a link to this file).
///
/// Non-obvious constraints:
///   - A build-tool plugin cannot tell which platform the target builds for (no destination in its
///     context, no build settings in its command's environment; checked 11-29 with `xcodebuild` for
///     macOS and iOS): the platform is the plugin's, not the build's.
///   - iOS: `tride-metal-<sha256>.filamat`, libraries for the package's own platform (`iphoneos` for
///     the mobile packages scenes carry). macOS: `tride-metal-macos-<sha256>.filamat`, `macosx`
///     libraries of the same mobile packages (TrideKit's Filament for macOS runs the MOBILE shader
///     model). A target applying both gets both, keyed apart.
///   - The compile hook is the one Tride builds its own materials with (fixed source name, minimum
///     OS = TrideKit's): the same package compiles to the same bytes everywhere.
import Foundation
import PackagePlugin

/// The platform a plugin builds libraries for.
enum MetalLibraryPlatform: String {
    case iOS = "ios"
    case macOS = "macos"

    /// The side files' name prefix (`PrecompiledMaterials` looks the same one up).
    var prefix: String { self == .iOS ? "tride-metal-" : "tride-metal-macos-" }
}

enum MetalLibraries {
    /// The `.trd` files among a target's files: a copied resource folder (`.copy("Scenes")`, an Xcode
    /// folder reference) is one entry, so it is walked for the scenes inside.
    static func scenes(in files: [Path]) -> [Path] {
        files.flatMap { file -> [Path] in
            if file.extension == "trd" { return [file] }
            var folder: ObjCBool = false
            let files = FileManager.default
            guard files.fileExists(atPath: file.string, isDirectory: &folder), folder.boolValue,
                  let walk = files.enumerator(at: URL(fileURLWithPath: file.string), includingPropertiesForKeys: nil)
            else { return [] }
            return walk.compactMap { $0 as? URL }.filter { $0.pathExtension == "trd" }
                .map(\.path).sorted().map { Path($0) }
        }
    }

    /// TrideKit's minimum iOS (`Package.swift` platforms): a library built for a newer iOS than the app
    /// runs on fails to load its functions.
    static let minimumIOS = "17.0"
    static let minimumMacOS = "14.0"

    static func commands(scenes: [Path], work: Path, matedit: Path, platform: MetalLibraryPlatform = .iOS) -> [Command] {
        guard !scenes.isEmpty else { return [] }
        let output = work.appending("materials")
        let name = platform == .iOS ? "TrideMaterials" : "TrideMaterialsMacOS"
        return [
            .prebuildCommand(
                displayName: "\(name): Metal libraries for \(scenes.count) scene(s)",
                executable: Path("/bin/sh"),
                arguments: ["-c", script, "tride-materials", output.string, work.appending("work").string,
                            matedit.string, minimumIOS, minimumMacOS, platform.rawValue, platform.prefix]
                    + scenes.map(\.string),
                outputFilesDirectory: output)
        ]
    }

    /// `$1` output, `$2` scratch, `$3` matedit, `$4` / `$5` minimum iOS / macOS, `$6` the platform the
    /// libraries are for (`ios` | `macos`), `$7` the side files' prefix, then the scenes.
    static let script = #"""
        set -eu
        out="$1"; work="$2"; matedit="$3"; min_ios="$4"; min_macos="$5"; target="$6"; prefix="$7"; shift 7
        mkdir -p "$out" "$work"
        export TMPDIR="$work"
        hook="$work/metal-compile.sh"
        cat > "$hook" <<'HOOK'
        #!/bin/sh
        set -eu
        in="$1"; out="$2"; platform="$4"; min_ios="$5"; min_macos="$6"; target="$7"
        tmp=$(mktemp -d)
        trap 'rm -rf "$tmp"' EXIT
        cp "$in" "$tmp/shader.metal"
        if [ "$target" = "ios" ] && [ "$platform" = "mobile" ]; then
          sdk=iphoneos; min="-mios-version-min=$min_ios"
        else
          sdk=macosx; min="-mmacosx-version-min=$min_macos"
        fi
        xcrun -sdk "$sdk" metal -x metal -c "$min" -o "$tmp/shader.air" "$tmp/shader.metal"
        xcrun -sdk "$sdk" metallib -o "$out" "$tmp/shader.air"
        HOOK
        chmod +x "$hook"
        one="$work/one.sh"
        cat > "$one" <<'ONE'
        #!/bin/sh
        set -eu
        out="$1"; work="$2"; matedit="$3"; hook="$4"; min_ios="$5"; min_macos="$6"; target="$7"; prefix="$8"
        trd="$9"; entry="${10}"
        pkg=$(mktemp "$work/pkg.XXXXXX")
        trap 'rm -f "$pkg" "$pkg.metal"' EXIT
        unzip -p "$trd" "$entry" > "$pkg"
        name="$prefix$(shasum -a 256 "$pkg" | cut -d' ' -f1).filamat"
        echo "$name" >> "$work/keep"
        [ -f "$out/$name" ] && exit 0
        "$matedit" -t metal -p -i "$pkg" -o "$pkg.metal" external-compile -- "$hook" "$min_ios" "$min_macos" "$target" >/dev/null
        mv "$pkg.metal" "$out/$name"
        ONE
        : > "$work/keep"
        for trd; do
          unzip -Z1 "$trd" | grep '\.filamat$' | while IFS= read -r entry; do
            printf '%s\0%s\0' "$trd" "$entry"
          done
        done | xargs -0 -n 2 -P 8 sh "$one" "$out" "$work" "$matedit" "$hook" "$min_ios" "$min_macos" "$target" "$prefix"
        for f in "$out"/"$prefix"*.filamat; do
          [ -e "$f" ] || continue
          grep -qx "$(basename "$f")" "$work/keep" || rm -f "$f"
        done
        echo "TrideMaterials ($target): $(sort -u "$work/keep" | wc -l | tr -d ' ') Metal-library package(s)"
        """#
}
