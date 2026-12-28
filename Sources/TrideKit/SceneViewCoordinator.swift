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
/// - While the scene waits for its first full frame (`TrideKitScene.awaitsWholeFrame`) the view draws
///   nothing new: it shows the prior frame or none until the frame is whole.
/// - A refused `preferredFPS` and knobs without a scene are each reported once per view.
/// - Both platforms draw from the view's own display link through `DrawPacer`: a due frame hands the
///   bridge the display periods its wake came late by (the scene's frame statistics).
/// - The view's distance is the core's (`screenPlace`, through `place(_:)`): its last answer goes back with the
///   next place, for the band between 1.0 and 1.25 screens.
/// - The scene's adaptive-load policy takes the view's `preferredFPS` and `pixelScale` as its
///   ceilings; while it is on, the view draws at the rate and pixel scale it decides (`AdaptationViewHost`,
///   re-applied on every decision), else at its own.

#if (os(iOS) || os(macOS)) && canImport(SwiftUI) && canImport(TrideKitFilamentBridge)

import Foundation
import QuartzCore

import TrideCore
import TrideKitFilamentBridge

@available(iOS 17.0, macCatalyst 17.0, *)
@_spi(TrideTesting) public class SceneViewCoordinator: NSObject, AdaptationViewHost {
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
    /// The core's last answer for the view's place, handed back with the next one (`place(_:)`).
    private var lastPlace: TrideScreenPlace?
    /// The bridge drew at least one frame (a view that comes near before it was ever on screen
    /// draws one, so it slides in with a picture).
    var drewOnce = false
    /// The view's own `preferredFPS` and `pixelScale`, as last applied: the policy's ceilings.
    var requestedFPS: Int?
    var requestedPixelScale: CGFloat?

    /// A view on screen draws when a frame is due (`needsRender`: a change, its picture still settling, or
    /// no frame of its first show timed yet); `.continuous` also every display frame while its scene
    /// plays. A paused scene would draw the same picture again: it draws on demand. A view without a scene
    /// (a host driving the bridge) keeps every frame.
    @MainActor
    static func draws(_ policy: TrideSceneView.RenderPolicy, scene: TrideKitScene?, _ bridge: FilamentBridge) -> Bool {
        if bridge.needsRender { return true }
        return policy == .continuous && scene?.isPlaying != false
    }

    /// One display frame at `distance`: on screen it draws what `draws` allows; near it draws only
    /// a view that has no picture yet (or a `stale` one, a shrunk layer); far it gives the swap chain
    /// and renderer back. `prepare` runs before a frame is drawn (the pace, a layer to restore). A due
    /// frame counts the display periods its wake came late by (`lateVsyncs`, the scene's `vsyncsMissed`).
    @MainActor
    func drawFrame(_ bridge: FilamentBridge, at distance: ScreenDistance, scene: TrideKitScene?, stale: Bool,
                   lateVsyncs: Int = 0, prepare: () -> Void) {
        screenDistance = distance
        // The scene's first frame is not whole yet, or its executors ended: the view keeps what it shows (prior
        // frame or none).
        if distance != .far, let scene, scene.awaitsWholeFrame || scene.keepsLastPicture { return }
        guard let scene else {
            drawNow(bridge, at: distance, scene: nil, stale: stale, lateVsyncs: lateVsyncs, prepare: prepare)
            return
        }
        scene.bookedDraw {
            drawNow(bridge, at: distance, scene: scene, stale: stale, lateVsyncs: lateVsyncs, prepare: prepare)
        }
    }

    @MainActor
    private func drawNow(_ bridge: FilamentBridge, at distance: ScreenDistance, scene: TrideKitScene?, stale: Bool,
                         lateVsyncs: Int, prepare: () -> Void) {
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

    /// The view's distance from the screen by the core's rule (`screenPlace`): `view` is its place in its
    /// window (`ScreenDistance.place(frame:screen:shown:)`), `nil` out of any window.
    @MainActor
    func place(_ view: TrideViewPlace?) -> ScreenDistance {
        let answer = screenPlace(last: lastPlace, view: view)
        lastPlace = answer
        return answer.distance
    }

    /// A view out of its window draws nothing: its swap chain and renderer go, the scene stays.
    @MainActor
    func leftWindow() {
        screenDistance = place(nil)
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
            return bridge.frameTransparent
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
        requestedFPS = preferredFPS
        // 60 is the draw rate the view always had; the scene's adaptive-load policy goes no higher.
        let own = rate.fps ?? 60
        scene?.adaptationView = self
        scene?.setAdaptationRateCeiling(own)
        let adapted = scene?.adaptedFPS
        drawRate = adapted ?? own
        scene?.setWakeRate(adapted ?? rate.fps)
        return drawRate
    }

    /// The pixel scale the view draws at: the scene's adaptive-load policy's while it is on (never above
    /// the view's own: `requested`, else the screen's), else `requested` (`nil` = the screen's).
    @MainActor
    func pixelScale(_ requested: CGFloat?, screenScale: CGFloat, scene: TrideKitScene?) -> CGFloat? {
        requestedPixelScale = requested
        scene?.setAdaptationScaleCeiling(Double(requested ?? screenScale), screenScale: Double(screenScale))
        return scene?.adaptedPixelScale.map { CGFloat($0) } ?? requested
    }

    /// The scene's policy decided anew: the platform view takes the rate and the pixel scale again.
    @MainActor
    func adaptationChanged() {}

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
