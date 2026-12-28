/// The SwiftUI view that shows a `TrideKitScene`: one call, the view connects the scene to its renderer.
///
/// ## Public API
/// - `TrideSceneView(scene:renderPolicy:pixelScale:preferredFPS:renderOverrides:handlesTouches:onLoaded:onError:)`.
/// - `TrideSceneView.RenderPolicy` — `.continuous` (every display frame while the scene plays) or
///   `.onDemand` (only frames a scene step changed: a paused or off-screen scene costs no GPU).
///
/// ## Non-obvious constraints
/// - The view connects the scene before the first frame, inside the SwiftUI update; `onLoaded` /
///   `onError` arrive on the next main-actor turn, so the host may change `@State` there. `play()`
///   may be called as soon as the scene exists.
/// - One view, one scene: the view takes the scene's identity, so another scene gets a new view. The
///   same scene in a second view at once moves to that view, and `subscribeDiagnostics` says so
///   (`.runtime`, subject `view`); a view shown again later (a card scrolled back) takes it back.
/// - `handlesTouches` may change at any time (a touch in flight is cancelled on the scene), `preferredFPS` too.
/// - Every scene view of the app draws with one Filament engine and shares its materials; a view
///   draws only while it shows on screen, and one more than a screen away gives its frame buffers
///   back (its last frame stays) — `FilamentMetalView`.
/// - `renderOverrides` may change at any time: the same view and scene draw with the new knobs from the
///   next frame, the scene's animations untouched. A scene that cannot be drawn reaches `onError`.
/// - macOS 14+ (AppKit): the same API; `handlesTouches` is the mouse — the primary button's
///   press, drag and release, a hover while the scene plays, the pointer leaving the view. No wheel
///   or pinch. It draws only with the real bridge (`FilamentMacOS` trait, or the released package).

#if (os(iOS) || os(macOS)) && canImport(SwiftUI) && canImport(MetalKit) && canImport(TrideKitFilamentBridge)

import SwiftUI
import TrideCore

@available(iOS 17.0, macCatalyst 17.0, *)
public struct TrideSceneView: View {
    /// When the view draws a frame.
    public enum RenderPolicy: Sendable {
        /// Every display frame while the scene plays and shows on screen; a paused one draws as `onDemand`.
        case continuous
        /// Only frames a scene step changed: a paused scene, or one scrolled off screen, draws nothing.
        /// With screen-space reflections or temporal anti-aliasing a change takes a few frames more: those
        /// effects read the frames before, and the view draws until the picture has settled.
        case onDemand
    }

    private let scene: TrideKitScene
    private let renderPolicy: RenderPolicy
    private let pixelScale: CGFloat?
    private let preferredFPS: Int?
    private let renderOverrides: TrideRenderOverrides?
    private let handlesTouches: Bool
    private let onLoaded: (@MainActor () -> Void)?
    private let onError: (@MainActor (Error) -> Void)?

    /// - Parameters:
    ///   - pixelScale: drawable pixels per point; `nil` = the screen's. Below it (e.g. 2 on a 3× phone)
    ///     a soft scene costs the GPU less.
    ///   - preferredFPS: frames drawn a second; the scene's logic is woken no more often but still runs
    ///     at 60 steps a second, so animations and timings stay the same. `nil` = today's rate (60
    ///     draws); above the screen's rate = the screen's; 0 or less = the default and one diagnostic.
    ///     Change it at any time — e.g. 30 on a hot or slow device.
    ///   - renderOverrides: the host's render knobs over the scene's render settings — MSAA on or off
    ///     (2, 4 or 8 samples), bloom, shadows, depth of field off; every `nil` field keeps the scene's
    ///     value, and `nil` draws the scene exactly as designed. Change it at any time, e.g. MSAA and
    ///     bloom off while `ProcessInfo.thermalState` is `.serious`. Same as
    ///     `TrideKitScene.setRenderOverrides(_:)`.
    ///   - handlesTouches: the view's touches go to the scene's own interactions (taps, drags, and a
    ///     follow of the finger while it touches; on the lift the scene hears the pointer leave);
    ///     `false` leaves them to the host. Either way the scene learns the view's size.
    ///   - onLoaded: the first frame is ready to draw. Keep a poster until `TrideKitScene.frameStats()`
    ///     counts a `gpuFramesTimed`, 10 s at most (a view that is not on the screen draws nothing and
    ///     counts none). It counts one for a paused scene as well. The first time an app shows a scene
    ///     its shaders may still compile then: a frame goes without what waits for them, and the picture
    ///     of a heavy scene may come seconds later, the view dark or in part until it does.
    ///   - onError: the view could not load the scene.
    public init(
        scene: TrideKitScene,
        renderPolicy: RenderPolicy = .continuous,
        pixelScale: CGFloat? = nil,
        preferredFPS: Int? = nil,
        renderOverrides: TrideRenderOverrides? = nil,
        handlesTouches: Bool = true,
        onLoaded: (@MainActor () -> Void)? = nil,
        onError: (@MainActor (Error) -> Void)? = nil
    ) {
        self.scene = scene
        self.renderPolicy = renderPolicy
        self.pixelScale = pixelScale
        self.preferredFPS = preferredFPS
        self.renderOverrides = renderOverrides
        self.handlesTouches = handlesTouches
        self.onLoaded = onLoaded
        self.onError = onError
    }

    public var body: some View {
        FilamentMetalView(
            renderPolicy: renderPolicy,
            pixelScale: pixelScale,
            preferredFPS: preferredFPS,
            renderOverrides: renderOverrides,
            scene: scene,
            handlesTouches: handlesTouches,
            onLoadError: { [onError] error in
                Task { @MainActor in onError?(error) }
            },
            onLoaded: { [scene, onLoaded] bridge in
                // Inside the SwiftUI update: connect now (before the first frame), tell the host later.
                scene.attachBridge(bridge)
                // Once the first frame is whole (the frame executor's comes in later turns): ready to draw, the
                // GPU may still compile for it.
                scene.whenFrameWhole { Task { @MainActor in onLoaded?() } }
            }
        )
        .id(ObjectIdentifier(scene))
    }
}

#endif
