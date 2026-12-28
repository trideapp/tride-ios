/// macOS: the SwiftUI `NSViewRepresentable` under `TrideSceneView` — a flipped `NSView` backed by a
/// `CAMetalLayer`, owning the `FilamentBridge` lifecycle as the iOS `MTKView` one does.
///
/// ## Public API (`@_spi(TrideTesting)`: Tride's own test hosts; apps use `TrideSceneView`)
/// - `FilamentMetalView` — the same initialiser and behaviour as on iOS: the scene built once from the
///   core's record, `renderPolicy`, `pixelScale` (`nil` = the window's `backingScaleFactor`),
///   `preferredFPS`, `renderOverrides`, `handlesTouches` (here the mouse, `MousePointer`).
/// - The view it makes is a `SceneMetalNSView` (module-internal, as iOS's `PointerMTKView`).
///
/// ## Non-obvious constraints
/// - Frames come from the view's own display link (`NSView.displayLink`, macOS 14+), gated to the
///   draw rate by `DrawPacer` (60 by default, as on iOS); the scene's tick loop takes the same view's
///   display (`TrideKitScene.tickDisplaySource`).
/// - On screen = in a window that is not occluded, of an app not hidden, the view not hidden and its
///   frame within the window; otherwise near (draws nothing, keeps its swap chain and renderer).
///   Out of a window it gives them back (far). The app becoming active again or the window showing
///   again draws one frame. No memory-warning path (that is iOS's Am. C).
/// - Points from the top-left (the view is flipped), as on iOS. The layer is sRGB (exact colour): without
///   a colour space a wide-gamut display would stretch the scene's colours.
/// - Drawn only by the real bridge (`FilamentMacOS` trait, or the released package); the stub draws
///   nothing and says so once.

#if os(macOS) && canImport(AppKit) && canImport(SwiftUI) && canImport(TrideKitFilamentBridge)

import AppKit
import QuartzCore
import SwiftUI

import TrideCore
import TrideKitFilamentBridge

@_spi(TrideTesting) public struct FilamentMetalView: NSViewRepresentable {
    public let onLoadError: ((Error) -> Void)?
    public let onLoaded: ((FilamentBridge) -> Void)?
    public let onBridgeCreated: ((FilamentBridge) -> Void)?

    public typealias RenderPolicy = TrideSceneView.RenderPolicy

    public let renderPolicy: RenderPolicy
    /// Drawable pixels per point; `nil` = the window's backing scale.
    public let pixelScale: CGFloat?
    public let preferredFPS: Int?
    public let renderOverrides: TrideRenderOverrides?
    public let scene: TrideKitScene?
    /// The view's mouse goes to `scene` (`MousePointer`); `false` leaves it to the host.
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

    public final class Coordinator: SceneViewCoordinator {
        weak var view: SceneMetalNSView?
        private var observers: [NSObjectProtocol] = []

        override init() {
            super.init()
            // An app shown again draws its scene again (its layer may come back without its frame).
            for name in [NSApplication.didBecomeActiveNotification, NSApplication.didUnhideNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    self?.bridge?.setNeedsRender()
                })
            }
        }

        deinit {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
        }

        /// One display frame of the view's link (already gated to the draw rate), `lateVsyncs` display
        /// periods after the vsync it was due on.
        @MainActor
        func draw(_ view: SceneMetalNSView, lateVsyncs: Int = 0) {
            drawCallbacks += 1
            guard let bridge else { return }
            drawFrame(bridge, at: place(view.viewPlace), scene: view.scene, stale: false, lateVsyncs: lateVsyncs) {
                let screen = view.window?.screen ?? NSScreen.main
                handPace(screenMaximum: screen?.maximumFramesPerSecond ?? 60, phoneHeldAt60: false, bridge)
            }
        }

        @MainActor
        func resize(_ size: CGSize) {
            bridge?.resize(size)
        }

        /// The scene's adaptive-load policy decided anew: the view's draw rate, the scene's wakes and the
        /// drawable's scale follow (`adaptationChanged`).
        @MainActor
        override func adaptationChanged() {
            guard let view else { return }
            view.drawRate = applyRenderRate(requestedFPS, scene: view.scene)
            applyPixelScale(requestedPixelScale, to: view, scene: view.scene)
        }

        /// The view's pixel scale — its own (`nil` = the window's backing scale) or the scene's policy's.
        @MainActor
        func applyPixelScale(_ requested: CGFloat?, to view: SceneMetalNSView, scene: TrideKitScene?) {
            let screen = view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
            let target = pixelScale(requested, screenScale: screen, scene: scene)
            if view.pixelScale != target { view.pixelScale = target }
        }
    }

    public func makeCoordinator() -> Coordinator { Coordinator() }

    public func makeNSView(context: Context) -> NSView {
        let view = SceneMetalNSView(frame: .zero)
        view.handlesTouches = handlesTouches
        view.scene = scene
        context.coordinator.renderPolicy = renderPolicy
        context.coordinator.view = view
        view.coordinator = context.coordinator
        context.coordinator.applyPixelScale(pixelScale, to: view, scene: scene)
        applyRenderRate(to: view, context.coordinator)
        handRenderOverrides(context.coordinator)

        let bridge = FilamentBridge(metalLayer: view.metalLayer, size: view.drawableSize)
        context.coordinator.bridge = bridge
        onBridgeCreated?(bridge)
        loadSceneIfNeeded(context.coordinator, view: view)
        return view
    }

    private func loadSceneIfNeeded(_ coordinator: Coordinator, view: SceneMetalNSView) {
        guard let transparent = coordinator.loadScene(scene, onLoaded: onLoaded, onLoadError: onLoadError) else { return }
        view.metalLayer.isOpaque = !transparent
    }

    public func updateNSView(_ view: NSView, context: Context) {
        // The bridge is never recreated — a SwiftUI body update must not lose the scene.
        guard let nsView = view as? SceneMetalNSView else { return }
        context.coordinator.renderPolicy = renderPolicy
        applyRenderRate(to: nsView, context.coordinator)
        handRenderOverrides(context.coordinator)
        context.coordinator.applyPixelScale(pixelScale, to: nsView, scene: scene)
        if nsView.scene !== scene { nsView.scene = scene }
        if nsView.handlesTouches != handlesTouches { nsView.handlesTouches = handlesTouches }
        loadSceneIfNeeded(context.coordinator, view: nsView)
    }

    private func applyRenderRate(to view: SceneMetalNSView, _ coordinator: Coordinator) {
        view.drawRate = coordinator.applyRenderRate(preferredFPS, scene: scene)
    }

    private func handRenderOverrides(_ coordinator: Coordinator) {
        coordinator.handRenderOverrides(renderOverrides, scene: scene)
    }

    public static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        (nsView as? SceneMetalNSView)?.stopDrawing()
        coordinator.bridge?.dispose()
        coordinator.bridge = nil
    }
}

/// The view under `FilamentMetalView` on macOS: a flipped, layer-backed `NSView` whose layer is the
/// `CAMetalLayer` the bridge draws into; it tells its scene its size at every layout, takes the
/// mouse for it with `handlesTouches`, and drives its frames with its own display link.
final class SceneMetalNSView: NSView {
    let metalLayer = CAMetalLayer()

    weak var coordinator: FilamentMetalView.Coordinator?

    /// The scene the view shows — it hears the size with or without the mouse.
    weak var scene: TrideKitScene? {
        didSet {
            guard oldValue !== scene else { return }
            releasePointer(on: oldValue)
            if oldValue?.tickDisplaySource === self { oldValue?.tickDisplaySource = nil }
            if window != nil { scene?.tickDisplaySource = self }
            reportSize()
        }
    }

    var handlesTouches = false {
        didSet { if !handlesTouches { releasePointer(on: scene) } }
    }

    /// Drawable pixels per point; `nil` = the window's backing scale.
    var pixelScale: CGFloat? {
        didSet { if oldValue != pixelScale { updateDrawable() } }
    }

    /// Frames a second the link draws (`DrawPacer`); 60 unless the view's `preferredFPS` says else.
    var drawRate = 60 {
        didSet {
            guard oldValue != drawRate else { return }
            drawPacer.setRate(drawRate)
            drawLink?.preferredFrameRateRange = CAFrameRateRange(
                minimum: Float(drawRate), maximum: Float(drawRate), preferred: Float(drawRate))
        }
    }

    private var drawPacer = DrawPacer(fps: 60)
    private var drawLink: CADisplayLink?
    private var occlusionObserver: NSObjectProtocol?
    private var trackingArea: NSTrackingArea?
    private var mouse = MousePointer()
    private var lastMousePoint = CGPoint.zero

    /// The layer's drawable in pixels (at least 1 × 1).
    var drawableSize: CGSize { metalLayer.drawableSize }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = false
        metalLayer.isOpaque = true
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metalLayer.drawableSize = CGSize(width: 1, height: 1)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func makeBackingLayer() -> CALayer { metalLayer }

    override var isFlipped: Bool { true }

    override var isOpaque: Bool { metalLayer.isOpaque }

    // A click on an inactive window reaches the scene, as a finger does on iOS.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: Size

    override func layout() {
        super.layout()
        updateDrawable()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawable()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawable()
    }

    private func updateDrawable() {
        let scale = pixelScale ?? window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        metalLayer.contentsScale = scale
        let size = CGSize(width: max(1, (bounds.width * scale).rounded()), height: max(1, (bounds.height * scale).rounded()))
        if metalLayer.drawableSize != size {
            metalLayer.drawableSize = size
            coordinator?.resize(size)
        }
        reportSize()
    }

    private func reportSize() {
        guard let scene, scene.viewportSize != bounds.size else { return }
        scene.setViewport(size: bounds.size)
    }

    // MARK: Window, visibility, frames

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
        occlusionObserver = nil
        guard let window else {
            stopDrawing()
            releasePointer(on: scene)
            if scene?.tickDisplaySource === self { scene?.tickDisplaySource = nil }
            coordinator?.leftWindow()
            return
        }
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.window?.occlusionState.contains(.visible) == true else { return }
                self.coordinator?.bridge?.setNeedsRender()
            }
        }
        updateDrawable()
        scene?.tickDisplaySource = self
        startDrawing()
    }

    /// The view's place for the core's rule (`screenPlace`): its frame in the window's content against the
    /// content's bounds; hidden (the view or an ancestor, the app, a window that shows nowhere now) the
    /// platform's verdict is «no pixel shows»; `nil` out of a window.
    var viewPlace: TrideViewPlace? {
        guard let window else { return nil }
        let hidden = isHiddenOrHasHiddenAncestor || NSApp?.isHidden == true || !window.occlusionState.contains(.visible)
        let shown: Bool? = hidden ? false : nil
        guard let content = window.contentView else {
            return ScreenDistance.place(frame: convert(bounds, to: nil), screen: .zero, shown: shown)
        }
        return ScreenDistance.place(
            frame: convert(bounds, to: nil), screen: content.convert(content.bounds, to: nil), shown: shown
        )
    }

    private func startDrawing() {
        guard drawLink == nil else { return }
        let link = displayLink(target: self, selector: #selector(displayFrame(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(
            minimum: Float(drawRate), maximum: Float(drawRate), preferred: Float(drawRate))
        link.add(to: .main, forMode: .common)
        drawLink = link
        drawPacer.reset()
        tellDisplayFrame(CACurrentMediaTime())
    }

    /// The display's clock for the scene's share of a frame, on the executor's path alone.
    private func tellDisplayFrame(_ timestamp: CFTimeInterval) {
        guard let scene, scene.drawsThroughFrameExecutor else { return }
        let screen = window?.screen ?? NSScreen.main
        scene.displayFrame(at: timestamp, refreshRate: Double(screen?.maximumFramesPerSecond ?? 60))
    }

    /// The link stops (the view left its window or is dismantled); the scene stays.
    func stopDrawing() {
        drawLink?.invalidate()
        drawLink = nil
    }

    @objc private func displayFrame(_ link: CADisplayLink) {
        tellDisplayFrame(link.timestamp)
        let displayHz = coordinator?.displayRefreshRate ?? 60
        guard drawPacer.admit(link.timestamp, linkPeriod: link.targetTimestamp - link.timestamp, displayHz: displayHz) else { return }
        coordinator?.draw(self, lateVsyncs: drawPacer.lateVsyncs)
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        // Always active: a menu bar panel of an app that is not frontmost still hears the hover.
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    private var pointerScene: TrideKitScene? { handlesTouches ? scene : nil }

    private func point(_ event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)
    }

    private func send(_ phases: [(TridePointerPhase, CGPoint)], to scene: TrideKitScene?) {
        guard let scene else { return }
        for (phase, at) in phases {
            lastMousePoint = at
            scene.pointer(phase, at: at)
        }
    }

    /// A scene that loses the mouse hears it leave (its drag stops, nothing thrown).
    private func releasePointer(on lost: TrideKitScene?) {
        send(mouse.release(at: lastMousePoint), to: lost)
    }

    override func mouseDown(with event: NSEvent) {
        guard let scene = pointerScene else { return super.mouseDown(with: event) }
        send(mouse.down(at: point(event)), to: scene)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let scene = pointerScene else { return super.mouseDragged(with: event) }
        send(mouse.drag(to: point(event)), to: scene)
    }

    override func mouseUp(with event: NSEvent) {
        guard let scene = pointerScene else { return super.mouseUp(with: event) }
        let at = point(event)
        send(mouse.up(at: at, inside: bounds.contains(at)), to: scene)
    }

    override func mouseMoved(with event: NSEvent) {
        guard let scene = pointerScene else { return super.mouseMoved(with: event) }
        send(mouse.hover(to: point(event), ticking: scene.isPlaying, bounds: bounds), to: scene)
    }

    override func mouseExited(with event: NSEvent) {
        guard let scene = pointerScene else { return super.mouseExited(with: event) }
        send(mouse.exit(at: point(event)), to: scene)
    }
}

#endif
