/// What the coordinator of `FilamentMetalView` does on every platform: the scene's one load into the
/// view's bridge, the render rate, the host's render knobs, the pace Filament hears, and the rule of
/// a display frame by the view's distance from the screen.
///
/// ## Public API (`@_spi(TrideTesting)`)
/// - `SceneViewCoordinator` — the base of `FilamentMetalView.Coordinator` (UIKit's `MTKView` delegate
///   on iOS, the AppKit view's on macOS); `bridge`, `drawCallbacks` and `screenDistance` are what
///   the view tests read.
///
/// ## Non-obvious constraints
/// - Platform pieces stay in the platform's view file: UIKit's foreground and memory notifications,
///   the shrunk layer and `MTKView` (iOS); the display link, window occlusion and the mouse (macOS).
/// - The scene is handed to the bridge once per view (`sceneLoadAttempted`), loaded or failed.
/// - A refused `preferredFPS` and knobs without a scene are each reported once per view.
/// - Both platforms draw from the view's own display link through `DrawPacer`: a due frame hands the
///   bridge the display periods its wake came late by (the scene's frame statistics).

#if (os(iOS) || os(macOS)) && canImport(SwiftUI) && canImport(TrideKitFilamentBridge)

import Foundation
import QuartzCore

import TrideCore
import TrideKitFilamentBridge

@available(iOS 17.0, macCatalyst 17.0, *)
@_spi(TrideTesting) public class SceneViewCoordinator: NSObject {
    var bridge: FilamentBridge?
    var renderPolicy: TrideSceneView.RenderPolicy = .continuous
    /// The scene was handed to the bridge (loaded or failed): the bridge takes one scene.
    var sceneLoadAttempted = false
    /// A refused `preferredFPS` was reported (once per view).
    var refusedRateReported = false
    /// The render knobs last handed to the scene; `.none` = none handed yet.
    var handedRenderOverrides: TrideRenderOverrides?? = .none
    /// Knobs without a scene were reported (once per view).
    var knobsWithoutSceneReported = false
    /// Frames the view draws a second, for the pace Filament hears.
    var drawRate = 60
    /// The pace last handed to the bridge (`RenderRate.filamentPace`); `nil` = none yet.
    private var handedPace: (refreshRate: Double, interval: Int)?
    /// Display frames the view was asked to draw (instrumentation: the rate tests count them).
    var drawCallbacks = 0
    /// Where the view stood from the screen at its last display frame.
    var screenDistance: ScreenDistance = .onScreen
    /// The bridge drew at least one frame (a view that comes near before it was ever on screen
    /// draws one, so it slides in with a picture).
    var drewOnce = false

    /// A view on screen draws what changed (`needsRender`); `.continuous` also every display frame
    /// while its scene plays, or while temporal anti-aliasing makes still frames differ. A paused
    /// scene without it would draw the same picture again: it draws on demand. A view without a
    /// scene (a host driving the bridge) keeps every frame.
    @MainActor
    static func draws(_ policy: TrideSceneView.RenderPolicy, scene: TrideKitScene?, _ bridge: FilamentBridge) -> Bool {
        if bridge.needsRender { return true }
        guard policy == .continuous else { return false }
        guard let scene, !scene.isPlaying else { return true }
        return bridge.temporalAntiAliasing
    }

    /// One display frame at `distance`: on screen it draws what `draws` allows; near it draws only
    /// a view that has no picture yet (or a `stale` one, a shrunk layer); far it gives the swap chain
    /// and renderer back. `prepare` runs before a frame is drawn (the pace, a layer to restore). A due
    /// frame counts the display periods its wake came late by (`lateVsyncs`, the scene's `vsyncsMissed`).
    @MainActor
    func drawFrame(_ bridge: FilamentBridge, at distance: ScreenDistance, scene: TrideKitScene?, stale: Bool,
                   lateVsyncs: Int = 0, prepare: () -> Void) {
        screenDistance = distance
        switch distance {
        case .onScreen:
            prepare()
            if Self.draws(renderPolicy, scene: scene, bridge) {
                bridge.countFrameDue(lateVsyncs: lateVsyncs)
                if bridge.render() { drewOnce = true }
            }
        case .near:
            if stale || !drewOnce {
                prepare()
                bridge.countFrameDue(lateVsyncs: lateVsyncs)
                if bridge.render() { drewOnce = true }
            }
        case .far:
            if bridge.hasSurface { bridge.releaseSurface() }
        }
    }

    /// The draw rate and the screen's refresh rate reach Filament when either changes (a rate
    /// change, the view moving to another screen).
    @MainActor
    func handPace(screenMaximum: Int, phoneHeldAt60: Bool, _ bridge: FilamentBridge) {
        let pace = RenderRate.filamentPace(drawRate: drawRate, screenMaximum: screenMaximum, phoneHeldAt60: phoneHeldAt60)
        if let handedPace, handedPace == pace { return }
        handedPace = pace
        bridge.setFrameRate(displayRefreshRate: pace.refreshRate, frameInterval: pace.interval)
    }

    /// The display's refresh rate the view's late vsyncs count in: the one handed to Filament (60 until then).
    var displayRefreshRate: Double { handedPace?.refreshRate ?? 60 }

    /// A view out of its window draws nothing: its swap chain and renderer go, the scene stays.
    @MainActor
    func leftWindow() {
        screenDistance = .far
        if let bridge, bridge.hasSurface { bridge.releaseSurface() }
    }

    /// Hands `scene` to the bridge on the first call that has both; `onLoaded` runs inside it (the host
    /// attaches there). The loaded scene's frame is transparent or not (`true` = the view lets what
    /// lies under it show); `nil` when nothing was loaded by this call.
    @MainActor
    func loadScene(_ scene: TrideKitScene?, onLoaded: ((FilamentBridge) -> Void)?,
                   onLoadError: ((Error) -> Void)?) -> Bool? {
        guard let bridge, let scene, !sceneLoadAttempted else { return nil }
        sceneLoadAttempted = true
        do {
            try scene.load(into: bridge)
            onLoaded?(bridge)
            // The host attached the scene in `onLoaded`: its environment says whether the frame has alpha.
            return bridge.environmentTransparent
        } catch {
            TrideLog.error("FilamentMetalView", "scene load failed: \(error.localizedDescription)")
            onLoadError?(error)
            return nil
        }
    }

    /// The draw rate the view takes (60 when none is asked or the one asked is refused) and the wake
    /// rate on the scene's tick loop; a refused value is reported once — on the scene's diagnostics
    /// when there is one.
    @MainActor
    func applyRenderRate(_ preferredFPS: Int?, scene: TrideKitScene?) -> Int {
        let rate = RenderRate.resolve(preferredFPS)
        if rate.refused, let requested = preferredFPS, !refusedRateReported {
            refusedRateReported = true
            let message = RenderRate.refusalMessage(requested)
            if let scene {
                scene.note(TrideKitDiagnostic(kind: .runtime, subject: "preferredFPS", message: message))
            } else {
                TrideLog.warning("FilamentMetalView", "\(message)")
            }
        }
        // 60 is the draw rate the view always had.
        let fps = rate.fps ?? 60
        drawRate = fps
        scene?.setWakeRate(rate.fps)
        return fps
    }

    /// The view's render knobs reach the scene when they change (the scene re-applies its settings on
    /// the same bridge). A view that never had knobs leaves the ones the host set on the scene.
    @MainActor
    func handRenderOverrides(_ renderOverrides: TrideRenderOverrides?, scene: TrideKitScene?) {
        if handedRenderOverrides == .none, renderOverrides == nil { return }
        guard handedRenderOverrides != .some(renderOverrides) else { return }
        handedRenderOverrides = .some(renderOverrides)
        if let scene {
            scene.setRenderOverrides(renderOverrides)
        } else if !knobsWithoutSceneReported {
            knobsWithoutSceneReported = true
            TrideLog.warning("FilamentMetalView", "renderOverrides need the view's scene: without one the knobs are ignored")
        }
    }
}

#endif
