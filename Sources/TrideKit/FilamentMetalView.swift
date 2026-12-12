/// SwiftUI `UIViewRepresentable` over an `MTKView`, owning the `FilamentBridge` lifecycle — the renderer
/// under `TrideSceneView` on iOS (macOS: `FilamentMetalView+AppKit.swift`).
///
/// ## Public API (`@_spi(TrideTesting)`: Tride's own test hosts; apps use `TrideSceneView`)
/// - `FilamentMetalView` — creates MTKView, builds the first non-nil `scene` once — at creation or on
///   a later update — from the core's scene record (`TrideKitScene.loadByRecord`), and drives
///   `render`/`dispose` through the coordinator.
/// - `FilamentMetalView.RenderPolicy` (= `TrideSceneView.RenderPolicy`) — `.continuous` (every display frame, the default) or `.onDemand`
///   (only frames with something new: the bridge's `needsRender`, raised by a tick that moved the
///   scene, a resize, the app returning to the foreground). A paused scene draws on demand under
///   either, unless its temporal anti-aliasing is on (`Coordinator.draws`).
/// - `pixelScale` — drawable pixels per point (`nil` = the screen's): a soft scene at 2× on a 3× phone
///   draws 44 % of the pixels, the compositor scales it up.
/// - `preferredFPS` — how many times a second the view's own display link draws and wakes `scene`'s tick loop;
///   `nil` = today's 60 draws and a tick every display frame. Changes live, nothing is recreated.
///   Filament hears it with the screen's refresh rate (`RenderRate.filamentPace`): its dynamic
///   resolution aims at the view's real frame time.
/// - `renderOverrides` — the host's render knobs, handed to `scene` (`TrideKitScene.setRenderOverrides`)
///   whenever the view's value changes; `nil` from the start leaves the scene's own knobs alone.
/// - `scene` hears the view's size at every layout, touches or not (the camera the view draws
///   through reaches the scene's ticks with it); `handlesTouches` gives it the view's finger too.
///
/// ## Non-obvious constraints
/// - Rendering stays on the main thread, driven by the view's own display link (MTKView's timer is paused):
///   the window screen's link, resting while the window scene is in the background; no `UIApplication.shared`,
///   so the view builds in app extensions too. The rules both platforms share (load,
///   rate, knobs, pace, the frame by distance) are `SceneViewCoordinator`'s; UIKit's pieces stay here.
/// - One view loads one scene: another scene needs a new view identity (`.id(…)`).
/// - `.onDemand` suits scenes without temporal effects (no TAA): a paused or off-screen scene then
///   costs no GPU at all. A frame Filament skips keeps `needsRender` up — the next display frame retries.
/// - By the view's distance from the screen (`ScreenDistance`), whatever the policy:
///   only a view showing on screen draws; one within a screen of it keeps its swap chain and renderer,
///   one further (or out of its window) gives them back and its layer keeps the last frame; a memory
///   warning takes them from near views too and shrinks far views' layers. The scene keeps ticking.
/// - The view is opaque unless the scene's environment frame is transparent: then the
///   layer lets what lies under the view show where nothing is drawn (the bridge's swap chain is
///   `CONFIG_TRANSPARENT`, the frame premultiplied), set once the scene is attached in `onLoaded`.
/// - A scene the core hands no record of is not built: `onLoadError` gets `TrideKitSceneNotBuiltError`
///   with the core's words. Without `scene` the view only makes its bridge (a host that drives it).

#if (os(iOS) || targetEnvironment(macCatalyst)) && canImport(SwiftUI) && canImport(MetalKit) && canImport(TrideKitFilamentBridge)

import SwiftUI
import MetalKit
import QuartzCore
import os

import TrideCore
import TrideKitFilamentBridge


/// SwiftUI view that renders a Tride scene with Filament (`FilamentBridge`) on an `MTKView`, and
/// owns the bridge's load / render / dispose lifecycle. iOS 17+.
@available(iOS 17.0, macCatalyst 17.0, *)
@_spi(TrideTesting) public struct FilamentMetalView: UIViewRepresentable {

    /// The scene failed to load. Called on the main thread, inside the SwiftUI update.
    public let onLoadError: ((Error) -> Void)?

    /// The scene is loaded. Called on the main thread, inside the SwiftUI update, with the bridge
    /// passed explicitly (a `@State` the parent set in `onBridgeCreated` is not visible yet). Attach
    /// at once and defer the rest: `onLoaded: { bridge in scene.attachBridge(bridge); Task { @MainActor
    /// in scene.play() } }`.
    public let onLoaded: ((FilamentBridge) -> Void)?

    /// Every bridge the view creates, before any scene is loaded into it (a host that drives the bridge
    /// itself). To connect a `TrideKitScene`, use `onLoaded`.
    public let onBridgeCreated: ((FilamentBridge) -> Void)?

    public typealias RenderPolicy = TrideSceneView.RenderPolicy

    public let renderPolicy: RenderPolicy

    /// Drawable pixels per point; `nil` = the screen's scale.
    public let pixelScale: CGFloat?

    /// Frames drawn a second, and the most the scene's logic is woken (it still steps 60 Hz over the
    /// elapsed time). `nil` = 60 draws and a wake every display frame; above the screen's rate = the
    /// screen's; 0 or less = the default and one warning. A rate above 60 on a ProMotion iPhone needs
    /// the app's `CADisableMinimumFrameDurationOnPhone`.
    public let preferredFPS: Int?

    /// The host's render knobs over the scene's render settings (`TrideKitScene.setRenderOverrides`):
    /// handed to `scene` whenever this value changes; changes live, nothing is recreated. Needs
    /// `scene` (without one it is ignored, with one warning).
    public let renderOverrides: TrideRenderOverrides?

    /// The scene the view shows, built from the core's record on the first update that brings it
    /// (later changes are ignored — show another scene with a new view identity, `.id(…)`). It hears
    /// the view's size at every layout, whether or not it takes the touches — with it the scene's ticks
    /// send the camera the view draws through (picking, Look at Camera tags). `nil` = a host that
    /// drives the bridge itself.
    public let scene: TrideKitScene?

    /// The view's touches go to `scene` — one finger's down / move / up, then cancel on the lift (a
    /// finger does not hover: the scene hears it leave), for its tap, drag and pointer listeners;
    /// `false` leaves them to the host. Don't stack a SwiftUI gesture over a forwarding view.
    /// It may change at any time (a host that lets the scene have the finger only on one screen):
    /// a touch in flight is cancelled on the scene.
    public let handlesTouches: Bool

    public init(
        renderPolicy: RenderPolicy = .continuous,
        pixelScale: CGFloat? = nil,
        preferredFPS: Int? = nil,
        renderOverrides: TrideRenderOverrides? = nil,
        scene: TrideKitScene? = nil,
        handlesTouches: Bool = true,
        onLoadError: ((Error) -> Void)? = nil,
        onLoaded: ((FilamentBridge) -> Void)? = nil,
        onBridgeCreated: ((FilamentBridge) -> Void)? = nil
    ) {
        self.renderPolicy = renderPolicy
        self.pixelScale = pixelScale
        self.preferredFPS = preferredFPS
        self.renderOverrides = renderOverrides
        self.scene = scene
        self.handlesTouches = handlesTouches
        self.onLoadError = onLoadError
        self.onLoaded = onLoaded
        self.onBridgeCreated = onBridgeCreated
    }

    public final class Coordinator: SceneViewCoordinator, MTKViewDelegate {
        /// The layer was shrunk to 1 × 1 on a memory warning while far (its last frame went with it).
        private(set) var layerShrunk = false
        /// The drawable size the layer and Filament were last given (`takeDrawableSize`).
        private(set) var takenSize: CGSize?
        /// Runs after every display frame the view's link hands in, drawn or not (view tests read
        /// the frame's sizes there).
        var afterFrameForTesting: (() -> Void)?
        weak var view: MTKView?
        private var foregroundObserver: NSObjectProtocol?
        private var memoryObserver: NSObjectProtocol?

        override init() {
            super.init()
            // The layer may come back from the background without its last frame.
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                self?.bridge?.setNeedsRender()
            }
            memoryObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.memoryWarning() }
            }
        }

        deinit {
            if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
            if let memoryObserver { NotificationCenter.default.removeObserver(memoryObserver) }
        }

        /// The size is taken before each frame (`takeDrawableSize`), not here.
        public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        /// MTKView's own timer stays paused: the view's display link draws (`draw(_:lateVsyncs:)`).
        public func draw(in view: MTKView) {}

        /// One display frame of the view's link (already gated to the draw rate), `lateVsyncs` display
        /// periods after the vsync it was due on.
        @MainActor
        func draw(_ view: PointerMTKView, lateVsyncs: Int) {
            drawCallbacks += 1
            guard let bridge else { return }
            drawFrame(bridge, at: distance(of: view), scene: view.scene, stale: layerShrunk, lateVsyncs: lateVsyncs) {
                takeDrawableSize(view, bridge)
                handPace(view, bridge)
            }
            afterFrameForTesting?()
        }

        /// The view's drawn size (its bounds × `contentScaleFactor`, rounded, as on macOS) reaches the
        /// layer and Filament before every frame that draws. MTKView hands its own size to the layer
        /// only from its own draw (seen on the simulator), and that never runs here; Filament draws into
        /// the layer's drawable at the size it was given, so a layer left at an older size is stretched
        /// over the view. The camera's framing for a new aspect follows at that frame, not at layout.
        @MainActor
        private func takeDrawableSize(_ view: MTKView, _ bridge: FilamentBridge) {
            let scale = view.contentScaleFactor
            let size = CGSize(width: (view.bounds.width * scale).rounded(), height: (view.bounds.height * scale).rounded())
            guard size.width >= 1, size.height >= 1, let layer = view.layer as? CAMetalLayer else { return }
            layerShrunk = false
            if layer.drawableSize != size { layer.drawableSize = size }
            if takenSize != size {
                takenSize = size
                bridge.resize(size)
            }
        }

        /// The draw rate and the screen's refresh rate reach Filament when either changes (a rate
        /// change, the view moving to another screen).
        @MainActor
        private func handPace(_ view: MTKView, _ bridge: FilamentBridge) {
            guard let screen = view.window?.windowScene?.screen else { return }
            handPace(screenMaximum: screen.maximumFramesPerSecond, phoneHeldAt60: Self.phoneHeldAt60, bridge)
        }

        /// The scene's adaptive-load policy decided anew: the view's draw rate, the scene's wakes and the
        /// drawable's scale follow (`adaptationChanged`).
        @MainActor
        override func adaptationChanged() {
            guard let view = view as? PointerMTKView else { return }
            view.drawRate = applyRenderRate(requestedFPS, scene: view.scene)
            applyPixelScale(requestedPixelScale, to: view, scene: view.scene)
        }

        /// A policy's scale was set on the view: back to `nil`, the view returns to its screen's.
        private var scaleAdapted = false

        /// The view's pixel scale — its own (`nil` = left to UIKit: the screen's) or the scene's policy's.
        @MainActor
        func applyPixelScale(_ requested: CGFloat?, to view: MTKView, scene: TrideKitScene?) {
            let windowScale = view.window?.screen.scale ?? view.traitCollection.displayScale
            let screen = windowScale > 0 ? windowScale : view.contentScaleFactor
            let target = pixelScale(requested, screenScale: screen, scene: scene)
            if let target {
                if view.contentScaleFactor != target { view.contentScaleFactor = target }
            } else if scaleAdapted, view.contentScaleFactor != screen {
                view.contentScaleFactor = screen
            }
            scaleAdapted = scene?.adaptedPixelScale != nil
        }

        /// An iPhone app draws at most 60 a second unless its Info.plist opts out.
        @MainActor private static let phoneHeldAt60: Bool = {
            UIDevice.current.userInterfaceIdiom == .phone
                && (Bundle.main.object(forInfoDictionaryKey: "CADisableMinimumFrameDurationOnPhone") as? Bool) != true
        }()

        /// Am. C on a memory warning: near views give their swap chain and renderer back, far ones
        /// also shrink their layer (its three drawables).
        @MainActor
        func memoryWarning() {
            guard let bridge else { return }
            switch screenDistance {
            case .onScreen:
                return
            case .near:
                if bridge.hasSurface { bridge.releaseSurface() }
            case .far:
                if bridge.hasSurface { bridge.releaseSurface() }
                // The layer alone: MTKView's own drawableSize would move its contentScaleFactor too.
                if let layer = view?.layer as? CAMetalLayer, !layerShrunk {
                    layerShrunk = true
                    layer.drawableSize = CGSize(width: 1, height: 1)
                }
            }
        }

        /// The view's frame in its window against the window's bounds (the screen it shows on); UIKit
        /// gives no verdict on its parents' clips.
        @MainActor
        private func distance(of view: MTKView) -> ScreenDistance {
            place(view.window.map {
                ScreenDistance.place(frame: view.convert(view.bounds, to: nil), screen: $0.bounds, shown: nil)
            })
        }
    }

    public func makeCoordinator() -> Coordinator { Coordinator() }

    public func makeUIView(context: Context) -> MTKView {
        let device = MTLCreateSystemDefaultDevice()
        if device == nil {
            TrideLog.error("FilamentMetalView", "No Metal device available — Filament cannot render")
        }
        let view = PointerMTKView(frame: .zero, device: device)
        // The view's own display link draws (`PointerMTKView.drawRate`); MTKView's timer never runs.
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        view.handlesTouches = handlesTouches
        view.scene = scene
        context.coordinator.renderPolicy = renderPolicy
        view.delegate = context.coordinator
        context.coordinator.view = view
        applyRenderRate(to: view, context.coordinator)
        handRenderOverrides(context.coordinator)
        view.framebufferOnly = false
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .depth32Float
        view.isOpaque = true
        context.coordinator.applyPixelScale(pixelScale, to: view, scene: scene)

        guard let metalLayer = view.layer as? CAMetalLayer else {
            preconditionFailure("MTKView must be backed by CAMetalLayer")
        }
        // The first drawableSize is .zero: start at 1×1, the real size arrives before the first frame
        // (`takeDrawableSize`).
        let initialSize = view.drawableSize == .zero
            ? CGSize(width: 1, height: 1)
            : view.drawableSize

        let bridge = FilamentBridge(metalLayer: metalLayer, size: initialSize)
        context.coordinator.bridge = bridge
        onBridgeCreated?(bridge)

        loadSceneIfNeeded(context.coordinator, view: view)
        return view
    }

    private func loadSceneIfNeeded(_ coordinator: Coordinator, view: MTKView) {
        guard let transparent = coordinator.loadScene(scene, onLoaded: onLoaded, onLoadError: onLoadError) else { return }
        view.isOpaque = !transparent
        view.backgroundColor = transparent ? .clear : nil
    }

    public func updateUIView(_ uiView: MTKView, context: Context) {
        // The size is taken before each frame; the bridge is never recreated — a SwiftUI body update
        // (an overlay changing) must not lose the scene. Only the policy, rate, knobs, scale, scene and
        // touches follow.
        context.coordinator.renderPolicy = renderPolicy
        applyRenderRate(to: uiView, context.coordinator)
        handRenderOverrides(context.coordinator)
        context.coordinator.applyPixelScale(pixelScale, to: uiView, scene: scene)
        if let view = uiView as? PointerMTKView {
            if view.scene !== scene { view.scene = scene }
            if view.handlesTouches != handlesTouches { view.handlesTouches = handlesTouches }
        }
        loadSceneIfNeeded(context.coordinator, view: uiView)
    }

    /// The draw rate on the view's link and the wake rate on the scene's tick loop (`applyRenderRate`).
    private func applyRenderRate(to view: MTKView, _ coordinator: Coordinator) {
        let fps = coordinator.applyRenderRate(preferredFPS, scene: scene)
        (view as? PointerMTKView)?.drawRate = fps
    }

    private func handRenderOverrides(_ coordinator: Coordinator) {
        coordinator.handRenderOverrides(renderOverrides, scene: scene)
    }

    public static func dismantleUIView(_ uiView: MTKView, coordinator: Coordinator) {
        (uiView as? PointerMTKView)?.stopDrawing()
        coordinator.bridge?.dispose()
        coordinator.bridge = nil
    }
}


/// `MTKView` that tells its `TrideKitScene` the view's size whenever it lays out and, with
/// `handlesTouches`, hands it one finger in view points (`FingerPhase`): down / move, and on the lift
/// up then cancel — a finger does not hover, so the scene hears it leave. Other fingers are ignored
/// (one pointer); without a scene it behaves as a plain `MTKView`. Its frames come from its own
/// display link, the window screen's, while it is in a window whose scene is not in the background,
/// gated to `drawRate` by `DrawPacer` (as the macOS view): the link's timestamps say which vsyncs the
/// main thread missed.
@available(iOS 17.0, macCatalyst 17.0, *)
final class PointerMTKView: MTKView {
    /// Frames a second the link draws; 60 unless the view's `preferredFPS` says else.
    var drawRate = 60 {
        didSet {
            guard oldValue != drawRate else { return }
            drawPacer.setRate(drawRate)
            drawLink?.preferredFrameRateRange = Self.range(drawRate)
        }
    }

    private var drawPacer = DrawPacer(fps: 60)
    /// `nonisolated(unsafe)` so `deinit` can invalidate it.
    nonisolated(unsafe) private var drawLink: CADisplayLink?
    nonisolated(unsafe) private var sceneObservers: [NSObjectProtocol] = []
    /// The screen the link follows: the window's, where its vsyncs and refresh rate come from.
    private(set) weak var linkScreen: UIScreen?
    /// Stands in for the window scene's state in tests (UIKit's own cannot be set there).
    var activationStateForTesting: UIScene.ActivationState?

    override init(frame: CGRect, device: MTLDevice?) {
        super.init(frame: frame, device: device)
        observeScene()
    }

    required init(coder: NSCoder) {
        super.init(coder: coder)
        observeScene()
    }

    /// Whether the link draws follows the window scene, never `UIApplication.shared` (unavailable in app
    /// extensions): a scene in the background submits no GPU work, so the link rests there, as
    /// MTKView's own timer does. The way back resumes it twice over: on `willEnterForeground`, and
    /// on `didActivate` for a link made in between, while the scene still says background.
    private func observeScene() {
        let center = NotificationCenter.default
        sceneObservers.append(center.addObserver(
            forName: UIScene.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, self.isOwnScene(note.object) else { return }
                self.drawLink?.isPaused = true
            }
        })
        for name in [UIScene.willEnterForegroundNotification, UIScene.didActivateNotification] {
            sceneObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, self.isOwnScene(note.object) else { return }
                    self.resumeDrawing()
                }
            })
        }
    }

    private func isOwnScene(_ object: Any?) -> Bool {
        (object as AnyObject?) === window?.windowScene
    }

    private var sceneInBackground: Bool {
        (activationStateForTesting ?? window?.windowScene?.activationState) == .background
    }

    deinit {
        for observer in sceneObservers { NotificationCenter.default.removeObserver(observer) }
        drawLink?.invalidate()
    }

    private static func range(_ fps: Int) -> CAFrameRateRange {
        CAFrameRateRange(minimum: Float(fps), maximum: Float(fps), preferred: Float(fps))
    }

    /// A link on the window's screen (an external display or a Catalyst window keeps its own rate),
    /// made anew when the view shows on another screen.
    private func startDrawing() {
        guard let screen = window?.screen else { return }
        if let drawLink, linkScreen === screen {
            // Moved straight into another window on the same screen: rest or run as its scene does.
            if sceneInBackground { drawLink.isPaused = true } else { resumeDrawing() }
            return
        }
        drawLink?.invalidate()
        let target = LinkTarget(self)
        let selector = #selector(LinkTarget.frame(_:))
        let link = screen.displayLink(withTarget: target, selector: selector)
            ?? CADisplayLink(target: target, selector: selector)
        link.preferredFrameRateRange = Self.range(drawRate)
        link.isPaused = sceneInBackground
        link.add(to: .main, forMode: .common)
        drawLink = link
        linkScreen = screen
        drawPacer.reset()
    }

    /// The window scene moved to another screen: a running link is made anew on it (`true`).
    @discardableResult
    private func followScreen() -> Bool {
        guard drawLink != nil, let screen = window?.screen, screen !== linkScreen else { return false }
        startDrawing()
        return true
    }

    /// The link stops (the view left its window or is dismantled); the scene stays.
    func stopDrawing() {
        drawLink?.invalidate()
        drawLink = nil
        linkScreen = nil
    }

    /// Back from the background: the gap is no lateness. A running link is left alone.
    private func resumeDrawing() {
        guard let drawLink, drawLink.isPaused else { return }
        drawPacer.reset()
        drawLink.isPaused = false
    }

    /// The link rests (the scene is in the background).
    var drawingPaused: Bool { drawLink?.isPaused ?? true }

    fileprivate func displayFrame(_ link: CADisplayLink) {
        if followScreen() { return }
        guard let coordinator = delegate as? FilamentMetalView.Coordinator else { return }
        guard drawPacer.admit(link.timestamp, linkPeriod: link.targetTimestamp - link.timestamp,
                              displayHz: coordinator.displayRefreshRate) else { return }
        coordinator.draw(self, lateVsyncs: drawPacer.lateVsyncs)
    }

    /// The link's target, holding the view weakly: a link retains its target until invalidated.
    private final class LinkTarget: NSObject {
        weak var view: PointerMTKView?
        init(_ view: PointerMTKView) { self.view = view }
        @objc func frame(_ link: CADisplayLink) {
            MainActor.assumeIsolated { view?.displayFrame(link) }
        }
    }

    /// The scene the view shows — it hears the size with or without the touches.
    weak var scene: TrideKitScene? {
        didSet {
            guard oldValue !== scene else { return }
            cancelTouch(on: oldValue)
            reportSize()
        }
    }

    var handlesTouches = false {
        didSet { if !handlesTouches { cancelTouch(on: scene) } }
    }

    /// The touch being followed.
    private weak var tracked: UITouch?

    private var touchScene: TrideKitScene? { handlesTouches ? scene : nil }

    /// A scene that loses the finger mid-touch hears it cancelled (its drag stops, nothing thrown),
    /// and the next finger is free.
    private func cancelTouch(on lost: TrideKitScene?) {
        guard let touch = tracked else { return }
        tracked = nil
        lost?.pointer(.cancel, at: touch.location(in: self))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        followScreen()
        reportSize()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            stopDrawing()
            (delegate as? FilamentMetalView.Coordinator)?.leftWindow()
        } else {
            startDrawing()
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        guard let scene = touchScene, tracked == nil, let touch = touches.first else { return }
        tracked = touch
        scene.finger(.began, at: touch.location(in: self))
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        forward(.moved, touches)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        forward(.ended, touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        forward(.cancelled, touches)
    }

    private func forward(_ phase: FingerPhase, _ touches: Set<UITouch>) {
        guard let scene = touchScene, let touch = tracked, touches.contains(touch) else { return }
        if phase == .ended || phase == .cancelled { tracked = nil }
        scene.finger(phase, at: touch.location(in: self))
    }

    private func reportSize() {
        guard let scene, scene.viewportSize != bounds.size else { return }
        scene.setViewport(size: bounds.size)
    }
}

#endif  // canImport SwiftUI && MetalKit
