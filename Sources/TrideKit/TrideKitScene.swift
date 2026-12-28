/// Orchestrates uniffi `TrideScene` ticks, the scene's signals and its view for iOS and macOS hosts.
///
/// ## Public API
/// - `TrideKitScene` — owns the Rust scene, `TickDriver` and a weak `FilamentBridge`; its view draws the core's
///   frame packets alone (`+FrameExecutor`); sound is `+Audio`, the app's pictures `+Images`.
/// - Signals (`subscribeEvents`, `subscribeStateChanges`), layers, inputs (`inputsJSON`, `setInputs`, `bindInput`),
///   touches (`setViewport`, `pointer`, `pick`), the page (`scroll`, `dragAxes`), `advance(scriptJSON:)`, the free
///   camera (`setViewCameraOrbit`), render knobs (`setRenderOverrides`), `frameStats()`.
///
/// ## Non-obvious constraints
/// - Threads (`ThreadRule.swift`): calls that step, draw, touch, subscribe or attach are `@MainActor` and stop a
///   Swift 5 caller off the main thread AT the call; the runtime-only calls (`setBinding`, …) are `nonisolated`.
/// - Ticks run without a bridge too: a headless scene still advances.
/// - The tick loop steps on TrideKit's preparation queue (`tickMode`): a wake applies the frame the queue
///   finished, then queues the next tick — the picture one display frame behind. Handlers hear a tick's signals
///   right AFTER its frame went to the view; `tickOnce`, `advance`, `reset`, `pause`, `pick` and `attachBridge`
///   apply the frame in flight first (`settleFrame`), new render knobs wait for none.
/// - The zero-time step of an attach is TrideKit's: its signals reach the handlers ahead of the next step's,
///   never inside the call that attached (a SwiftUI view update). Subscribe before `play()` for `onEnter`.
/// - Before every step each sound tells the runtime what sounds now, and a moved default camera goes with
///   `set_viewport` (Look at Camera tags turn on that step).
/// - `preferredFPS` paces the wakes; the core still steps 60 Hz. The render knobs are laid in the core, never here.
/// - One live view at a time: attaching elsewhere moves the scene and reports `.runtime` (subject `view`).

import Foundation
import Observation
import os
import simd

#if canImport(TrideCore)
@_exported import TrideCore
#endif

#if canImport(TrideKitFilamentBridge)
import TrideKitFilamentBridge
#if os(macOS) && canImport(AppKit)
import AppKit
#endif

/// Signpost intervals for Instruments (`tick`): free unless a trace records them.
private let signposts = OSSignposter(subsystem: "studio.tride.kit", category: "Performance")

// MARK: - Scene signals

/// Clones of one generator: evaluated by the core, drawn by the view (`moduleInstanceCounts()`).
@_spi(TrideTesting) public struct TrideModuleInstanceCount: Equatable, Sendable {
    public let generator: String
    public let evaluated: Int
    public let drawn: Int
}

/// An event the scene reported: a state's `onEnter` / `onExit`, a transition's or a listener's
/// `reportEvent`.
public struct TrideKitEvent: Sendable, Equatable, CustomStringConvertible {
    /// The event's public name (`events[].name`).
    public let name: String
    /// The reporting action's constant payload.
    public let payload: [String: TrideValue]

    public init(name: String, payload: [String: TrideValue] = [:]) {
        self.name = name
        self.payload = payload
    }

    public var description: String {
        guard !payload.isEmpty else { return name }
        let fields = payload.keys.sorted().map { "\($0): \(payload[$0].map(String.init(describing:)) ?? "")" }
        return "\(name) {\(fields.joined(separator: ", "))}"
    }
}

/// One state-machine layer's transition.
public struct TrideKitStateChange: Sendable, Equatable, CustomStringConvertible {
    /// Layer index in execution order — `currentState()` reads the last one.
    public let layerIndex: Int
    /// Layer slug (`layers[].id`).
    public let layerId: String
    /// State the layer left.
    public let from: String
    /// State the layer entered.
    public let to: String
    /// Transition slug — for an edge into a rule node, the rule's id.
    public let transition: String

    public init(layerIndex: Int, layerId: String, from: String, to: String, transition: String) {
        self.layerIndex = layerIndex
        self.layerId = layerId
        self.from = from
        self.to = to
        self.transition = transition
    }

    public var description: String { "\(layerId): \(from) → \(to) (\(transition))" }
}

/// Token of one `subscribeEvents` / `subscribeStateChanges` registration — pass it to
/// `TrideKitScene.unsubscribe(_:)`.
public struct TrideKitSubscription: Hashable, Sendable {
    let id: UInt64
}

/// A scene event or a layer's transition, as the tick raised it.
typealias SceneSignal = SceneSignalInbox.Signal

/// Takes the runtime's callbacks during `TrideScene.tick` — they fire synchronously on the ticking
/// thread (the preparation queue or the main thread), BEFORE the tick's frame reaches the view —
/// and keeps them, in order, until that frame is applied and `TrideKitScene` hands them to the host.
final class SceneSignalInbox: TrideOutgoingEventListener, TrideLayerStateChangeListener,
    @unchecked Sendable
{
    enum Signal {
        case event(TrideKitEvent)
        case stateChange(TrideKitStateChange)
    }

    private let lock = NSLock()
    private var pending: [Signal] = []

    func onOutgoingEvent(name: String, payload: [String: TrideValue]) {
        let event = TrideKitEvent(name: name, payload: payload)
        lock.withLock { pending.append(.event(event)) }
    }

    func onLayerStateChange(change: TrideStateChange) {
        let stateChange = TrideKitStateChange(
            layerIndex: Int(change.layerIndex),
            layerId: change.layerId,
            from: change.from,
            to: change.to,
            transition: change.transition
        )
        lock.withLock { pending.append(.stateChange(stateChange)) }
    }

    func drain() -> [Signal] {
        lock.withLock {
            defer { pending.removeAll() }
            return pending
        }
    }
}

/// A Tride scene for an iOS host: the Tride runtime (`TrideScene`) plus its connection to the
/// Filament view. Drives a CADisplayLink tick loop and applies each tick's changes to the view.
/// One scene per view: a `FilamentBridge` builds one scene for its lifetime.
///
/// ### Typical usage in SwiftUI
///
/// ```swift
/// @State private var scene: TrideKitScene?
///
/// FilamentMetalView(
///   scene: scene,
///   onLoaded: { bridge in
///       scene?.attachBridge(bridge)
///       Task { @MainActor in scene?.play() }
///   }
/// )
/// .task {
///   scene = try? TrideKitScene(trdBytes: trd)
/// }
/// ```
///
/// `onLoaded` hands the bridge over explicitly and runs inside the SwiftUI update: attach at once,
/// defer `play()` and any `@State` write to the next main-actor turn.
@available(iOS 17.0, macCatalyst 17.0, *)
@MainActor
@Observable
public final class TrideKitScene {

    /// Rust runtime handle, owned for the life-time of this object.
    /// uniffi releases on `deinit`. `nonisolated(unsafe)`: the core serialises every call with its
    /// own lock, so the runtime-only calls reach it from any thread (`ThreadRule.swift`).
    nonisolated(unsafe) let trideScene: TrideScene

    /// The sound the scene hears, by input (`TrideKitScene+Audio`).
    @ObservationIgnored let audio = SceneAudioInputs()

    /// The app's pictures by `(name, revision)` (`TrideKitScene+Images`) and the latest request
    /// per image input.
    @ObservationIgnored let hostImages = HostImageStore()
    @ObservationIgnored var imageRequests = HostImageRequests()

    /// Where the `TrideMaterials` plugin's libraries are looked for: the scene's bundle, then the app's.
    @ObservationIgnored let materialBundles: [Bundle]

    /// The tick queue's handle of the frame executor that draws the scene, nil before a view built it.
    @ObservationIgnored
    var frameExecutor: FilamentFrameExecutor?
    /// What the executor's last `apply` said.
    @ObservationIgnored
    var frameApplied = FilamentFrameApplied()
    /// The background held the last `apply`: the packet waits in the executor, and with it everything after.
    @ObservationIgnored
    var executorHeld = false
    /// The resource portion applied, the rest of its full frame not packed yet (`loadThroughExecutor`).
    @ObservationIgnored
    var frameRestDue = false
    /// The wait for the executor's first full frame after the attach, nil once it is in
    /// (`TrideKitScene+FrameExecutor`): the view draws nothing new meanwhile.
    @ObservationIgnored
    var executorSettle: ExecutorSettle?
    /// The executor gave up waiting for the rest of a full frame (Am. A, R7): the view shows
    /// what came, and a standing scene steps without time once a second until the frame is whole
    /// (`TrideKitScene+FrameExecutor`). nil otherwise.
    @ObservationIgnored
    var executorRest: ExecutorRest?
    /// Whether the app heard that this first show's rest does not come (R7): once a show.
    @ObservationIgnored
    var firstShowStall = FirstShowStall()
    /// How this show's executors fared (`TrideKitScene+FrameExecutor`).
    @ObservationIgnored
    var executorShow = ExecutorShow()
    /// The view `frameExecutor` draws in. From a load to the attach the scene is still shown in the view
    /// before, which hears nothing of the new executor.
    @ObservationIgnored
    weak var executorView: FilamentBridge?
    /// The executor's `apply` calls since load (`preparationReport`).
    @ObservationIgnored
    var executorApplies = 0
    /// The core has something to pack that no pack took yet — knobs that moved, or the executor's word
    /// (`needsPack`): a pause and the end of a wait for a frame pack it (`packStanding`).
    @ObservationIgnored
    var packDue = false
    /// A standing pack asked for by the executor is queued / while a frame was in flight.
    @ObservationIgnored
    var packQueued = false
    @ObservationIgnored
    var packAgain = false
    /// What the display frame gives the executor on the main thread, and when the call in progress uses
    /// it up (nil: no call with a share), `TrideKitScene+FrameExecutor`.
    @ObservationIgnored
    var frameShare = FrameShare()
    @ObservationIgnored
    var shareEnds: Double?
    /// When the executor's last `apply` returned: what the call does after it is its tail.
    @ObservationIgnored
    var lastApplyEnd = 0.0
    /// TrideKit's whole work on the main thread by display frame, while the executor draws the scene.
    @ObservationIgnored
    var mainBook = MainBook()
    /// `play()` came while the first frame was waited for: the core hears of it when the wait ends.
    @ObservationIgnored
    var resumeDue = false

    /// Scene signals of the running tick, drained once its frame is applied.
    private let signals = SceneSignalInbox()
    /// Signals of the zero-time step TrideKit runs itself to hand a new view the whole frame — handed out ahead of the next step's, not inside the call
    /// that attached (a SwiftUI view update): the initial `onEnter` events reach the handlers
    /// subscribed before `play()`, as the first step's.
    @ObservationIgnored
    private var heldSignals: [SceneSignal] = []
    /// Signals on their way to the handlers, in the runtime's order (`deliverSignals`).
    @ObservationIgnored
    private var untold: [SceneSignal] = []
    /// `deliverSignals` is at its queue: a step a handler makes adds to it and leaves the telling to it.
    @ObservationIgnored
    private var telling = false
    @ObservationIgnored
    private var eventHandlers: [(id: UInt64, handler: @MainActor (TrideKitEvent) -> Void)] = []
    @ObservationIgnored
    private var stateHandlers: [(id: UInt64, handler: @MainActor (TrideKitStateChange) -> Void)] = []
    @ObservationIgnored
    private var diagnosticHandlers: [(id: UInt64, handler: @MainActor (TrideKitDiagnostic) -> Void)] = []
    /// Problems waiting for the handlers (delivered with the tick's signals).
    @ObservationIgnored
    private var pendingDiagnostics: [TrideKitDiagnostic] = []
    /// Problems already reported — each `(kind, subject, message)` once per scene.
    @ObservationIgnored
    private var reportedDiagnostics: Set<String> = []
    /// How many of the process's core notices (`CoreNotices`) this scene has handed to its diagnostics.
    @ObservationIgnored
    private var coreNoticeCursor = 0
    @ObservationIgnored
    private var nextSubscriptionId: UInt64 = 1

    @ObservationIgnored
    private(set) weak var bridge: FilamentBridge?
    /// The bridge of the view showing the scene, `nil` once disposed (the adaptive-load feed's counters).
    var attachedBridge: FilamentBridge? { bridge.flatMap { $0.isDisposed ? nil : $0 } }
    /// The adaptive-load policy's state (`TrideKitScene+Adaptation`).
    @ObservationIgnored
    let adaptationFeed = AdaptationFeed()
    /// The view's size in points for the pointer; `.zero` until the view reports it. Observable.
    public private(set) var viewportSize: CGSize = .zero
    /// What the last `set_viewport` carried: a tick sends it again only when the view or its camera moved.
    @ObservationIgnored
    private var sentViewport: (size: CGSize, camera: TrideHostCamera?)?
    @ObservationIgnored
    private var tickDriver: TickDriver?

#if os(macOS) && canImport(AppKit)
    /// macOS: the view whose display paces the tick loop (`TickDriver.displaySource`), set by the
    /// view showing the scene while it is in a window; `nil` = the main screen's.
    @ObservationIgnored
    weak var tickDisplaySource: NSView? {
        didSet { tickDriver?.displaySource = tickDisplaySource }
    }
#endif

    /// Which thread ticks this scene: `.background` — TrideKit's preparation queue, the
    /// frame shown one display frame later; `.mainThread` — the main thread, as before 0.19.0.
    /// Starts at `defaultTickMode`. A change waits for the frame in flight and takes effect at the
    /// next wake.
    public var tickMode: TrideKitTickMode = .background {
        didSet {
            guard tickMode != oldValue else { return }
            settleFrame()
        }
    }

    /// The tick mode of every scene made from now on: `.background` by default. One line takes an
    /// app back to the main-thread tick — `TrideKitScene.defaultTickMode = .mainThread` before the
    /// first scene loads; the switch stays until a later release removes it and says so in its notes.
    public static var defaultTickMode: TrideKitTickMode = .background

    /// The frame the preparation queue is making; at most one per scene.
    @ObservationIgnored
    var inFlight: PreparedFrame?
    /// Time of the wakes that found the frame unfinished — handed to the next tick.
    @ObservationIgnored
    private var carriedMs: Float = 0
    /// Counters of the background tick (`preparationReport`).
    @ObservationIgnored
    private var preparation = PreparationCounters()
    /// The showing view's render rate: the tick loop wakes at most this often; `nil` = every
    /// display frame. Set by the view, kept across `pause()` / `play()`.
    @ObservationIgnored
    private(set) var wakeRate: Int?

    /// `true` while the scene's clock runs (`play()` … `pause()`). Observable: a SwiftUI view that reads
    /// it updates when it changes.
    public private(set) var isPlaying: Bool = false

    /// Why the scene is drawn only in part, in the core's words; `nil` = drawn whole. The same text went
    /// to the diagnostics (`partialDraw`).
    @_spi(TrideTesting) @ObservationIgnored
    public private(set) var partialDrawNotice: String?

    /// Load a `.trd` on the calling (main) actor. For a large scene prefer `load(_:)`, which reads the
    /// archive off the main thread.
    ///
    /// - Throws: `TrideError` for an archive the runtime cannot read or a scene it refuses (e.g. one
    ///   from a newer editor).
    public convenience init(trdBytes: Data) throws {
        try self.init(parsed: Self.parse(trdBytes), bundle: nil)
    }

    /// Load a `.trd` that ships in `bundle` — a Swift package's `Bundle.module`, say. The Metal
    /// libraries the `TrideMaterials` plugin built for it are looked for there, then in `Bundle.main`.
    public convenience init(trdBytes: Data, bundle: Bundle) throws {
        try self.init(parsed: Self.parse(trdBytes), bundle: bundle)
    }

    /// Load a `.trd`, reading the archive and building the runtime off the main thread.
    public static func load(_ trdBytes: Data) async throws -> TrideKitScene {
        let parsed = try await Task.detached(priority: .userInitiated) { try parse(trdBytes) }.value
        return try TrideKitScene(parsed: parsed, bundle: nil)
    }

    /// `load(_:)` for a `.trd` that ships in `bundle` (see `init(trdBytes:bundle:)`).
    public static func load(_ trdBytes: Data, bundle: Bundle) async throws -> TrideKitScene {
        let parsed = try await Task.detached(priority: .userInitiated) { try parse(trdBytes) }.value
        return try TrideKitScene(parsed: parsed, bundle: bundle)
    }

    /// What loading produces before the scene is wired on the main actor. The runtime handle is safe to
    /// hand over: the core guards it with its own lock.
    private struct Parsed: @unchecked Sendable {
        let scene: TrideScene
        let bytes: Int
    }

    /// The runtime reads the archive once — TrideKit has no zip reader of its own. The core's notices
    /// are taken before (the first take tells the runtime to leave the log to TrideKit) and after the
    /// load (its own notices).
    nonisolated private static func parse(_ trdBytes: Data) throws -> Parsed {
        CoreNotices.pull()
        defer { CoreNotices.pull() }
        return Parsed(scene: try TrideScene.load(trdBytes: trdBytes), bytes: trdBytes.count)
    }

    private init(parsed: Parsed, bundle: Bundle?) throws {
        self.trideScene = parsed.scene
        self.materialBundles = PrecompiledMaterials.bundles(scene: bundle)
        self.tickMode = Self.defaultTickMode
        _ = try trideScene.subscribeEvents(listener: signals)
        _ = try trideScene.subscribeLayerStateChanges(listener: signals)
        CoreNotices.open(self)
        TrideLog.info("TrideKitScene", "loaded TrideScene from \(parsed.bytes) bytes"
        )
    }

    /// Manifest's view-model bindings as seen by the Rust runtime —
    /// includes regular bindings (`number`/`bool`/`vec3`/`color`/
    /// `enum`) and triggers (`kind == "trigger"`). Used by hosts that
    /// want to validate a custom-authored `.trd` declares the keys
    /// their UI calls into. Any thread: it only asks the runtime, like `validateBindings`.
    nonisolated public func availableBindings() -> [TrideKitBinding] {
        trideScene.listBindings().map(TrideKitBinding.init)
    }

    /// The binding's current value. Throws `TrideError.InvalidBinding` for a name the scene does not
    /// declare.
    nonisolated public func getBinding(_ name: String) throws -> TrideValue {
        try trideScene.getBinding(name: name)
    }

    /// The host's render knobs over the scene's render settings; `nil` = the scene's settings exactly.
    /// Observable. Set with `setRenderOverrides(_:)` or a view's `renderOverrides`.
    public private(set) var renderOverrides: TrideRenderOverrides?

    /// The render settings the scene's designer chose (every default resolved), whatever the knobs
    /// say: what `renderOverrides` departs from. `nil` when the scene authors none. Any thread.
    nonisolated public var sceneRenderSettings: TrideRenderSettings? {
        trideScene.renderSettings()
    }

    /// Lay the host's render knobs over the scene's render settings — e.g. MSAA and bloom off while
    /// the phone runs hot. Every `nil` field keeps the scene's value; `nil` (or no field set) returns
    /// to the scene's settings exactly. Bloom, shadows and depth of field only switch off (`true`
    /// keeps the scene's); MSAA goes both ways, with 2, 4 or 8 samples (another count keeps the
    /// scene's, with one warning). Dynamic resolution goes both ways too
    /// (`TrideDynamicResolutionOverride`: Filament draws the scene at fewer pixels while the GPU is
    /// behind; scales clamped as Filament does, minScale 1/1024…2, maxScale minScale…2, each clamp said
    /// once; `temporalEffects: false` switches it off whatever this says). Takes effect from the next frame on the same view, the scene's
    /// state and animations untouched; the knobs are not saved to the file. Before the scene is
    /// shown they wait for its view.
    public func setRenderOverrides(_ overrides: TrideRenderOverrides?) {
        TrideKitThreadRule.requireMain()
        let knobs = overrides == TrideRenderOverrides() ? nil : overrides
        guard knobs != renderOverrides else { return }
        renderOverrides = knobs
        // The core keeps them beside its inputs: nothing here waits for the step under way.
        if frameExecutor != nil { handKnobsToCore() }
    }

    /// Per generator with module symbols (cloner clones, L-system modules): how many instances the
    /// core evaluated and how many the attached view draws — test / debug introspection (a device
    /// check reads «all 40 000 drawn» instead of guessing by eye). `drawn` is 0 without a view: the
    /// instances of the batch renderables of the generator's node (`renderable/node/{uid}/batch/…`,
    /// `executorEntities`), each while shown.
    @_spi(TrideTesting) public func moduleInstanceCounts() -> [TrideModuleInstanceCount] {
        TrideKitThreadRule.requireMain()
        waitForWholeFrame()
        let entities = drawnEntities()
        return trideScene.listGenerators().compactMap { generator in
            guard !generator.modules.isEmpty else { return nil }
            let evaluated = generator.modules.reduce(0) { sum, module in
                sum + trideScene.generatorModuleTransforms(id: generator.id, symbol: module.symbol).count / 64
            }
            var drawn = 0
            if let bridge, let node = generator.nodeUid {
                drawn = entities.filter { $0.key.hasPrefix("renderable/node/\(node)/batch/") }
                    .reduce(0) { $0 + max(0, bridge.drawnInstanceCount(ofEntity: $1.value)) }
            }
            return TrideModuleInstanceCount(generator: generator.id, evaluated: evaluated, drawn: drawn)
        }
    }

    /// Verify that the loaded manifest declares every binding/trigger
    /// in `required`. Throws `MissingBindingsError` listing the missing
    /// keys so hosts can surface a friendly error UI rather than a
    /// failure on the first `setBinding` (it throws `InvalidBinding` on
    /// an undeclared name).
    ///
    /// The check is name-only; binding `kind` matching is **not**
    /// asserted here (a host swapping `progress` from `number` to
    /// `vec3` would still pass — that's a per-app concern). Add a
    /// per-app type check on top if needed.
    nonisolated public func validateBindings(_ required: [String]) throws {
        let declared = Set(trideScene.listBindings().map { $0.name })
        let missing = required.filter { !declared.contains($0) }
        guard missing.isEmpty else {
            throw MissingBindingsError(missing: missing, declared: Array(declared).sorted())
        }
    }

    /// The code of a scene drawn in part when the core gave none: the core's own (`frame_failures.rs`).
    nonisolated static let partialDrawCode = "host"

    /// The core's problems of the node materials' records (a stale one, a package the archive does not hold
    /// or the core refused), each in the core's words under its code: no packet carries them.
    private func tellMaterialRecordProblems() {
        for problem in trideScene.materialGraphProblems() {
            note(TrideKitDiagnostic(kind: .load, subject: problem.slug, message: problem.message, code: problem.code))
        }
    }

    /// What the scene draws only in part: added to `partialDrawNotice` (the reasons joined
    /// by `; `, as Android) and said once to the diagnostics, under the core's `code` when it gave one.
    func notePartialDraw(_ notice: String, code: String? = nil) {
        partialDrawNotice = partialDrawNotice.map { "\($0); \(notice)" } ?? notice
        note(TrideKitDiagnostic(
            kind: .runtime, subject: "partialDraw", message: notice, code: code ?? Self.partialDrawCode))
    }

    /// Build the scene in `bridge` — what `FilamentMetalView` does: the frame executor opened on it and the
    /// scene's resources asked for. A scene the core hands no frames of is not built
    /// (`TrideKitSceneNotBuiltError`), one the bridge refuses ends with the bridge's error.
    @_spi(TrideTesting) public func load(into bridge: FilamentBridge) throws {
        if frameExecutor != nil {
            // The frame in flight was packed for the executor of the view it shows in now: it lands there
            // before that executor goes.
            settleFrame()
            // A wait for that view's frame ends here.
            executorRest = nil
            if let settle = executorSettle {
                executorSettle = nil
                if resumeDue { tellResumed() }
                for body in settle.onWhole { body() }
            }
            // The view may live on: what its executor says from here on is its own.
            executorView?.frameExecutorPump = nil
            executorView?.pumpFrameExecutor(in: 0)
            executorView = nil
            frameExecutor = nil
        }
        // A new build says its own reasons only.
        partialDrawNotice = nil
        executorShow = ExecutorShow()
        try loadThroughExecutor(into: bridge)
    }

    /// The world matrix of every node, light and camera the attached view draws, as its
    /// TransformManager composes it (16 numbers, column-major) — by node uid and light / camera id;
    /// one the view has no entity for is left out. For checks (the parity gate); `[:]` before
    /// `attachBridge`.
    @_spi(TrideTesting) public func nodeWorlds() -> [String: [Float]] {
        waitForWholeFrame()
        guard let bridge, !bridge.isDisposed else { return [:] }
        var out: [String: [Float]] = [:]
        for (address, entity) in executorEntities(on: bridge) {
            guard let slash = address.firstIndex(of: "/"),
                  ["node", "light", "camera"].contains(address[..<slash]),
                  let world = bridge.worldTransform(ofEntity: entity) else { continue }
            out[String(address[address.index(after: slash)...])] = world.map(\.floatValue)
        }
        return out
    }

    /// The scene camera the attached view draws through, by camera id; nil for the view's own
    /// camera or no view. For checks: the camera whose entity Filament has on the View.
    @_spi(TrideTesting) public var drawnCamera: String? {
        waitForWholeFrame()
        guard let bridge, !bridge.isDisposed else { return nil }
        let seen = bridge.viewCameraEntity
        guard seen != 0 else { return nil }
        let prefix = "camera/"
        return executorEntities(on: bridge)
            .first { $0.key.hasPrefix(prefix) && $0.value == seen }
            .map { String($0.key.dropFirst(prefix.count)) }
    }

    /// The Filament entity of each object the attached view draws, by the address the core gives it
    /// (`node/{uid}`, `light/{id}`, `camera/{id}`, `renderable/node/{uid}/…`), as
    /// `FilamentBridge.frameExecutorEntity(ofHandle:)` gives one; `[:]` before `attachBridge`. For checks.
    @_spi(TrideTesting) public func drawnEntities() -> [String: Int32] {
        bridge.map { $0.isDisposed || frameExecutor == nil ? [:] : executorEntities(on: $0) } ?? [:]
    }

    private func executorEntities(on bridge: FilamentBridge) -> [String: Int32] {
        let handles: [TrideFrameHandle]
        do {
            handles = try trideScene.frameHandles()
        } catch {
            note(TrideKitDiagnostic(kind: .runtime, subject: "frameHandles", message: error.localizedDescription))
            return [:]
        }
        var out: [String: Int32] = [:]
        for h in handles {
            let entity = bridge.frameExecutorEntity(ofHandle: h.handle)
            if entity != 0 { out[h.address] = entity }
        }
        return out
    }

    /// Wire the scene to the bridge its view built it in (`load(into:)`; `FilamentMetalView`'s
    /// `onLoaded`). Another bridge later takes the scene over (a view shown again). A scene no view built
    /// draws nothing, said once; it runs all the same.
    @_spi(TrideTesting) public func attachBridge(_ bridge: FilamentBridge) {
        TrideKitThreadRule.requireMain()
        let began = CACurrentMediaTime()
        // The frame in flight was prepared for the view it shows in now: it lands there first.
        settleFrame()
        // One view shows one scene: a view still showing it stops following it from here on.
        if let shown = self.bridge, shown !== bridge, !shown.isDisposed {
            note(TrideKitDiagnostic(
                kind: .runtime, subject: "view",
                message: "the scene is already shown in another view — one view shows one scene, so that view stops following it; give each view its own TrideKitScene"))
        }
        self.bridge = bridge
        // The frame statistics are this scene's in this view: from zero, whatever the view counted before.
        bridge.resetFrameCounts()
        // The default camera stands where the core frames the scene for the view's aspect.
        timed("framing") { bridge.defaultFramingSource = coreDefaultFraming() }
        guard frameExecutor != nil else {
            note(TrideKitDiagnostic(
                kind: .load, subject: "scene", message: "scene not built: load(into:) comes before attachBridge"))
            deliverDiagnostics()
            return
        }
        executorView = bridge
        releaseUnshownPictures()
        // Read before the first step ticks: the core's lock is the queue's from then on.
        tellMaterialRecordProblems()
        tellFrameAlpha(to: bridge)
        watchDynamicResolution(on: bridge)
        // The executor's first frame is a full one: its zero-time step ticked on the build queue and applied in
        // later turns; the view draws nothing new meanwhile.
        firstShowStall.newShow()
        timed("first step") { beginExecutorSettle() }
        mainBook.attached(CACurrentMediaTime() - began)
        bridge.setNeedsRender()
    }

    /// Orbit the bridge's default viewport camera — the view's own — around the framed asset
    /// (`yaw` / `pitch` radians; `distanceScale` × the framing distance, 1 = as framed; after
    /// `useFreeCamera`, about the pose it took over). It moves whatever the View shows; the View
    /// shows it while the scene has no known camera of its own or the free camera is on.
    @_spi(TrideTesting) public func setViewCameraOrbit(yaw: Float, pitch: Float, distanceScale: Float) {
        TrideKitThreadRule.requireMain()
        bridge?.setViewCameraOrbit(yaw: yaw, pitch: pitch, distanceScale: distanceScale)
        bridge?.setNeedsRender()
    }

    /// The view looks through its own camera — the bridge's default one, the free camera:
    /// the scene hears it as looking, and the View shows it from the next tick, a
    /// switch of the scene's camera meanwhile included. Off: it frames a scene without a camera.
    @_spi(TrideTesting) public var freeCamera: Bool { looksThroughOwnCamera }
    @ObservationIgnored private var looksThroughOwnCamera = false

    /// Turn the free camera on: the bridge's camera takes the pose and lens of the camera the View
    /// shows (no jump), and the scene hears it as looking before the next tick.
    @_spi(TrideTesting) public func useFreeCamera() {
        TrideKitThreadRule.requireMain()
        guard !looksThroughOwnCamera else { return }
        bridge?.useFreeCamera()
        looksThroughOwnCamera = true
        pushViewport()
    }

    /// Turn the free camera off: from the next tick the View shows the scene's camera active then —
    /// one a state machine or a binding switched to meanwhile included.
    @_spi(TrideTesting) public func useSceneCamera() {
        TrideKitThreadRule.requireMain()
        guard looksThroughOwnCamera else { return }
        looksThroughOwnCamera = false
        pushViewport()
    }

    // MARK: - Pointer input

    /// The view's size in points. The bridge's default camera goes with it, so the
    /// scene picks through the camera the user sees.
    public func setViewport(size: CGSize) {
        TrideKitThreadRule.requireMain()
        viewportSize = size
        pushViewport()
    }

    /// Queue a pointer event at `point` (view points from the top-left). The scene picks what is
    /// under it and runs its listeners — taps, drags — on the next tick.
    public func pointer(_ phase: TridePointerPhase, at point: CGPoint) {
        TrideKitThreadRule.requireMain()
        pushViewport()
        do {
            try trideScene.pointer(phase: phase, x: Float(point.x), y: Float(point.y))
        } catch {
            note(TrideKitDiagnostic(kind: .runtime, subject: "pointer", message: error.localizedDescription))
            deliverDiagnostics()
        }
    }

    /// Bind source `source` to the scene's number input `input`: from the next tick the runtime
    /// writes it from the source, mapped `mapping` (`nil`: the speed 0…2 screens / s, the pass
    /// 0…1, onto 0…1), and `setBinding` on it is refused until `unbindInput`. Binding it again
    /// replaces the binding; `reset()` keeps it, a new scene starts with none. A refusal (an input
    /// the scene lacks, not a number, computed or driven by the scene's own pointer interactions,
    /// an empty or non-finite range) throws.
    nonisolated public func bindInput(
        _ input: String,
        to source: TrideInputSource,
        mapping: TrideInputMapping? = nil
    ) throws {
        try trideScene.bindInput(input: input, source: source, mapping: mapping)
    }

    /// The app writes input `input` again; it keeps its value. `true` when it was bound.
    @discardableResult
    nonisolated public func unbindInput(_ input: String) -> Bool {
        (try? trideScene.unbindInput(input: input)) ?? false
    }

    /// The app's bindings, in the order they were made.
    nonisolated public func boundInputs() -> [TrideBoundInput] {
        trideScene.boundInputs()
    }

    /// Your scroll view, in points: how far it is scrolled (`offset`), its visible height
    /// (`extent`) and where the scene sits in it (`sceneTop`, `sceneHeight`). Call it whenever any of
    /// them changes while a scroll source is bound (`bindInput`); the bound inputs read the speed
    /// and the scene's pass through the view on the next tick. A value that is not finite, an
    /// `extent` of 0 or less or a negative `sceneHeight` is refused with a diagnostic, and the last
    /// report stays.
    public func scroll(offset: Double, extent: Double, sceneTop: Double, sceneHeight: Double) {
        TrideKitThreadRule.requireMain()
        do {
            try trideScene.scroll(offset: offset, extent: extent, sceneTop: sceneTop, sceneHeight: sceneHeight)
        } catch {
            note(TrideKitDiagnostic(kind: .runtime, subject: "scroll", message: error.localizedDescription))
            deliverDiagnostics()
        }
    }

    /// The directions the scene's drag interactions claim — `y`: it wants vertical swipes too,
    /// which a scroll view around it would otherwise take.
    nonisolated public func dragAxes() -> TrideDragAxes {
        trideScene.dragAxes()
    }

    /// Every node under `point`, nearest first — empty when no listener of the scene targets a node.
    public func pick(at point: CGPoint) -> [TrideKitHit] {
        TrideKitThreadRule.requireMain()
        // Pick what the view shows: the frame in flight lands first.
        settleFrame()
        pushViewport()
        return trideScene.pick(x: Float(point.x), y: Float(point.y)).map(TrideKitHit.init)
    }

    /// The view size and the bridge's own camera — always, looking while `freeCamera` is on,
    /// framing otherwise: the core chooses which camera the View shows and packs it;
    /// nothing here reads the View or the core to decide.
    /// `onlyIfMoved`: skipped when both equal what the last call sent (the tick's check).
    private func pushViewport(onlyIfMoved: Bool = false) {
        guard viewportSize.width > 0, viewportSize.height > 0 else { return }
        var camera: TrideHostCamera?
        if let bridge {
            var position = simd_float3()
            var rotation = simd_float4(0, 0, 0, 1)
            var yfov: Float = 0
            bridge.defaultCamera(position: &position, rotation: &rotation, yfov: &yfov)
            camera = TrideHostCamera(
                x: position.x, y: position.y, z: position.z,
                qx: rotation.x, qy: rotation.y, qz: rotation.z, qw: rotation.w,
                yfov: yfov,
                framing: !looksThroughOwnCamera
            )
        }
        if onlyIfMoved, let sent = sentViewport, sent.size == viewportSize, sent.camera == camera { return }
        do {
            try trideScene.setViewport(
                width: Float(viewportSize.width), height: Float(viewportSize.height), camera: camera
            )
            sentViewport = (viewportSize, camera)
        } catch {
            note(TrideKitDiagnostic(kind: .runtime, subject: "setViewport", message: error.localizedDescription))
            deliverDiagnostics()
        }
    }

    /// Set a view-model binding value. Mirror of `TrideScene.setBinding(name:value:)`
    /// — kept here only to expose the API on the high-level wrapper so
    /// callers don't have to reach into `trideScene` directly.
    ///
    /// Setting a value shows nothing by itself: the next `tick()` (from the CADisplayLink driver)
    /// sees the new value.
    nonisolated public func setBinding(_ name: String, _ value: TrideValue) throws {
        try trideScene.setBinding(name: name, value: value)
    }

    /// Every input of the scene with its limits and labels, and the values `setInputs` takes, as JSON:
    /// `{"inputs":[{name, kind, value, default, options?, min?, max?, maxLength?, multiline?,
    /// computed?, doc?, settings?, missingGlyphs?}], "values":{name: value}}` — the bytes every
    /// host gets. An input with `settings` is the one a settings screen shows; `kind` `"string"` is text.
    nonisolated public func inputsJSON() throws -> String {
        try trideScene.inputsJson()
    }

    /// Write a batch of input values at once. `json` is an object of input names and values
    /// (`{"greeting":"Hi","amount":7500}`); the scene checks them all and the good ones land together
    /// for the next `tick()`. A value outside its limits is refused with a code, never cut or
    /// clamped (the input keeps its text), and listed in the report. With `strict` nothing is written
    /// unless every value is good. A picture for an image input goes through `setImage`, not here.
    /// Throws `TrideError.InvalidBinding` when `json` is not a JSON object (nothing is written).
    @discardableResult
    nonisolated public func setInputs(json: String, strict: Bool = false) throws -> TrideKitInputsReport {
        let report = try trideScene.setInputsJson(valuesJson: json, strict: strict)
        return try JSONDecoder().decode(TrideKitInputsReport.self, from: Data(report.utf8))
    }

    /// Fire a manifest trigger (`start`, `reset`, …).
    nonisolated public func trigger(_ name: String) throws {
        try trideScene.trigger(name: name)
    }

    /// Read the value the core holds at `pointer` (JSON-encoded): a node's pose, visibility or
    /// weights from its node table (`/node/{uid}/…`), or scene state. `nil` when the pointer
    /// names nothing the core holds.
    @_spi(TrideTesting) nonisolated public func readProperty(_ pointer: String) -> String? {
        trideScene.readProperty(pointer: pointer)
    }

    /// Current state of the LAST state-machine layer; per-layer state is
    /// `layerCurrentState(at:)` / `currentState(ofLayer:)`.
    nonisolated public func currentState() -> String {
        trideScene.currentState()
    }

    /// Number of state-machine layers (`0` for an SM-less scene).
    nonisolated public var layerCount: Int {
        Int(trideScene.layerCount())
    }

    /// Slug of the layer at `index` — what `TrideKitStateChange.layerId` carries.
    nonisolated public func layerId(at index: Int) -> String? {
        guard let i = UInt32(exactly: index) else { return nil }
        return trideScene.layerId(index: i)
    }

    /// Human-readable name of the layer at `index`.
    nonisolated public func layerName(at index: Int) -> String? {
        guard let i = UInt32(exactly: index) else { return nil }
        return trideScene.layerName(index: i)
    }

    /// Current state of the layer at `index`.
    nonisolated public func layerCurrentState(at index: Int) -> String? {
        guard let i = UInt32(exactly: index) else { return nil }
        return trideScene.layerCurrentState(index: i)
    }

    /// Current state of the layer whose slug is `layerId`.
    nonisolated public func currentState(ofLayer layerId: String) -> String? {
        (0..<layerCount).first { self.layerId(at: $0) == layerId }.flatMap { layerCurrentState(at: $0) }
    }

    /// Receive the events the scene reports — on the main actor, right after their
    /// tick's frame went to the view, so the host reacts in the frame that shows them (the
    /// tick ran off the main thread, the picture one display frame behind it). Handlers run in
    /// registration order; a handler must not tick the scene.
    @discardableResult
    public func subscribeEvents(
        _ handler: @escaping @MainActor (TrideKitEvent) -> Void
    ) -> TrideKitSubscription {
        TrideKitThreadRule.requireMain()
        let token = makeSubscription()
        eventHandlers.append((token.id, handler))
        return token
    }

    /// Receive every layer's transitions, with the layer — same delivery as
    /// `subscribeEvents`, interleaved with the events in the order the runtime produced them.
    @discardableResult
    public func subscribeStateChanges(
        _ handler: @escaping @MainActor (TrideKitStateChange) -> Void
    ) -> TrideKitSubscription {
        TrideKitThreadRule.requireMain()
        let token = makeSubscription()
        stateHandlers.append((token.id, handler))
        return token
    }

    /// Receive the problems the scene runs into (`TrideKitDiagnostic`) — on the main actor, after the
    /// tick that met them, or right after the call that failed. The log gets them too, once, at
    /// `warning` (`TrideKitLog`). The core's notices (`.runtime`, code `core.notice`) come here
    /// whatever the log's level: a handler subscribed after the scene handed some out gets those at
    /// once, the rest with the next tick.
    @discardableResult
    public func subscribeDiagnostics(
        _ handler: @escaping @MainActor (TrideKitDiagnostic) -> Void
    ) -> TrideKitSubscription {
        TrideKitThreadRule.requireMain()
        let token = makeSubscription()
        diagnosticHandlers.append((token.id, handler))
        for message in CoreNotices.since(0).notices.prefix(coreNoticeCursor) {
            handler(CoreNotices.diagnostic(message))
        }
        return token
    }

    /// Stop a `subscribeEvents` / `subscribeStateChanges` / `subscribeDiagnostics` handler. Unknown
    /// tokens are ignored.
    public func unsubscribe(_ subscription: TrideKitSubscription) {
        TrideKitThreadRule.requireMain()
        eventHandlers.removeAll { $0.id == subscription.id }
        stateHandlers.removeAll { $0.id == subscription.id }
        diagnosticHandlers.removeAll { $0.id == subscription.id }
        adaptationFeed.handlers.removeAll { $0.id == subscription.id }
    }

    /// Start the CADisplayLink tick loop. Idempotent — re-calling while
    /// already playing is a no-op. The first wake steps by the display link's nominal frame
    /// duration (one display frame), so a freshly-started loop never emits a giant first step;
    /// later wakes step by the time since the last, at most two frames of the render rate. The
    /// runtime is told its loop resumes (the scroll speed is measured afresh).
    public func play() {
        TrideKitThreadRule.requireMain()
        guard !isPlaying else { return }
        // A step of a frame's late rest is still on the build queue: the loop's ticks come after it.
        landRestStep()
        // The core lands it once no sealed tick is pending: with a step of the first frame on the build
        // queue the call would hold the main thread for that whole step. No time moves until the wait
        // ends, so it is told then, before the loop's first tick (`finishExecutorSettle`).
        if executorSettle != nil { resumeDue = true } else { tellResumed() }
        let driver = TickDriver { [weak self] dtMs in
            self?.wake(dtMs: dtMs)
        }
        driver.setPreferredRate(wakeRate)
#if os(macOS) && canImport(AppKit)
        driver.displaySource = tickDisplaySource
#endif
        driver.start()
        tickDriver = driver
        isPlaying = true
        // Until a first frame awaited is whole its executor stands (`beginExecutorSettle`).
        if executorSettle == nil { bridge?.setFrameExecutorPaused(false) }
        TrideLog.debug("TrideKitScene", "play()")
    }

    /// The loop stood (or never ran): the scroll view's move since then is no speed.
    func tellResumed() {
        resumeDue = false
        do {
            try trideScene.resume()
        } catch {
            note(TrideKitDiagnostic(kind: .runtime, subject: "resume", message: error.localizedDescription))
            deliverDiagnostics()
        }
    }

    /// The view's render rate reaches the tick loop, at once when playing: the core is woken
    /// at most `fps` times a second and steps its fixed 60 Hz over the time since the last wake.
    func setWakeRate(_ fps: Int?) {
        guard wakeRate != fps else { return }
        wakeRate = fps
        tickDriver?.setPreferredRate(fps)
    }

    /// The rate the running tick loop wakes at; `nil` when paused or waking every display frame.
    var tickLoopRate: Int? { tickDriver?.preferredRate }

    /// Steps the scene ran (instrumentation: the rate tests count the loop's wakes).
    @ObservationIgnored
    private(set) var tickCount = 0

    /// Stop the CADisplayLink tick loop. Runtime keeps its current
    /// state — `play()` resumes from where we left off. For a *clean*
    /// reset, call `reset()`.
    public func pause() {
        TrideKitThreadRule.requireMain()
        // The frame in flight is shown: a paused scene stands where its last tick left it.
        settleFrame()
        carriedMs = 0
        tickDriver?.stop()
        tickDriver = nil
        isPlaying = false
        bridge?.setFrameExecutorPaused(true)
        // No tick of the loop packs a frame's late rest any more: the pump's steps do (R7), and its `apply` hears
        // whether the last tick left some of the frame behind.
        bridge?.pumpFrameExecutor(in: 0)
        // What came after the last tick (a knob): no tick is coming to pack it.
        if packDue { packStanding() }
        TrideLog.debug("TrideKitScene", "pause()")
    }

    /// Return the scene to how it loaded — the initial states, every binding at its declared default,
    /// the glTF's own pose — and run one zero-time step, so the initial `onEnter` actions run and their
    /// events reach the handlers like any tick's. A trigger the scene names `reset` is an ordinary
    /// trigger: fire it with `trigger("reset")`. Before the view's `onLoaded` the view is still empty when this
    /// returns, as after `tickOnce`.
    public func reset() throws {
        TrideKitThreadRule.requireMain()
        settleFrame()
        endFirstFrameIfWhole()
        // Signals from before the reset are of a scene that is gone: reset's step enters it afresh.
        heldSignals.removeAll()
        untold.removeAll()
        // The core's whole frame after the reset is a new first show (R7).
        firstShowStall.newShow()
        try trideScene.reset()
        let ticked = tickAndApply(dtMs: 0)
        // The core packs nothing of the scene reset before a tick: the step of its own a standing scene is due.
        // A playing one has its loop's, unless it is paused before it: `pause` packs what is due.
        if !ticked, frameExecutor != nil {
            // A first frame still waited for steps by itself.
            executorSettle?.owesTick = true
            packDue = true
            packStanding()
        }
    }

    /// One step now, its frame applied. Public so smoke tests and unit
    /// tests can drive the scene without a runloop. Before the view's `onLoaded` the step is taken all the same and
    /// nothing is waited for: the view is still empty when this returns and shows the scene, this step in it,
    /// once its first frame is whole. A snapshot of that first show waits until `frameStats()` counts a
    /// `gpuFramesTimed`, 10 s at most (a view that is not on the screen draws nothing and counts none).
    public func tickOnce(dtMs: Float) {
        TrideKitThreadRule.requireMain()
        // Synchronous whatever the mode: the frame in flight lands, then this step on this thread.
        settleFrame()
        endFirstFrameIfWhole()
        tickAndApply(dtMs: dtMs)
    }

    /// Replay a host script and show where it ends: the timer a
    /// host would drive — `{deltaMs, inputs}` ticks, `{until, maxMs}` waits for a scene event —
    /// run by the Rust player in one call, its final state shown like one tick's. The scene's
    /// clock continues from there. A script the runtime cannot read stops at step 0 with the reason;
    /// it throws only when the runtime itself fails. Before the view's `onLoaded` the view is still empty when
    /// this returns, as after `tickOnce`, and a snapshot waits as there.
    @discardableResult
    public func advance(scriptJSON: String) throws -> TrideKitAdvance {
        TrideKitThreadRule.requireMain()
        settleFrame()
        endFirstFrameIfWhole()
        audio.hear(trideScene) { note($0) }
        pushViewport(onlyIfMoved: true)
        let result = try trideScene.advance(scriptJson: scriptJSON)
        for diagnostic in result.tick.diagnostics { note(evaluationDiagnostic(diagnostic)) }
        // Without a view the state waits in the core: `attachBridge` asks for its whole frame.
        if let bridge, frameExecutor != nil { runExecutor(on: bridge) }
        releaseUnshownPictures()
        deliverSignals()
        TrideLog.debug("TrideKitScene", "advance: ticks=\(result.ticks)")
        guard let step = result.stoppedStep else { return .completed(ticks: Int(result.ticks)) }
        return .stopped(step: Int(step), reason: result.stoppedReason ?? "stopped", ticks: Int(result.ticks))
    }

    // MARK: - Private

    /// The core's default framing in the bridge's shape. A framing the core cannot give is noted
    /// once and handed back empty (`orbitDistance` 0): the bridge then keeps the camera's last pose.
    func coreDefaultFraming() -> FilamentBridgeFramingSource {
        let core = trideScene
        return { [weak self] aspect in
            do {
                let f = try core.defaultFraming(aspect: aspect)
                return FilamentBridgeFraming(
                    eye: SIMD3(f.eyeX, f.eyeY, f.eyeZ), target: SIMD3(f.targetX, f.targetY, f.targetZ),
                    yfov: f.yfov, znear: f.near, zfar: f.far, orbitDistance: f.orbitDistance)
            } catch {
                MainActor.assumeIsolated {
                    self?.note(TrideKitDiagnostic(
                        kind: .runtime, subject: "defaultFraming", message: error.localizedDescription))
                }
                return FilamentBridgeFraming()
            }
        }
    }

    /// Dynamic resolution the host turned on needs Filament's frame times: said once if none come. The
    /// knobs alone decide (`temporalEffects: false` switches it off whatever they say), so no call here
    /// waits for the core.
    func watchDynamicResolution(on bridge: FilamentBridge) {
        guard let knobs = renderOverrides, knobs.dynamicResolution?.enabled == true, knobs.temporalEffects != false
        else { return }
        bridge.watchFrameTime { [weak self] in
            self?.note(TrideKitDiagnostic(
                kind: .runtime, subject: "dynamicResolution",
                message: "dynamic resolution is on, but this GPU backend (Metal) times no frame: Filament keeps the full resolution"))
        }
    }

    /// Run a single runtime tick and, once a view shows the scene, apply its frame.
    ///
    /// The runtime tick is **always** executed, even before the bridge
    /// has been attached — this lets headless smoke harnesses (e.g.
    /// `TrideKitSceneSmokeTest`) drive the scene without standing up a
    /// Metal context, and matches the lifecycle of host SwiftUI apps
    /// which may want to set inputs and tick a few frames during cold
    /// load before the renderer is on screen.
    ///
    /// `countsTick`: a tick of the loop on the main thread, counted in the view's `frameStats`.
    /// `false`: the tick failed.
    @discardableResult
    func tickAndApply(dtMs: Float, countsTick: Bool = false) -> Bool {
        tickCount += 1
        // What every input sounds like now — the step reads it.
        audio.hear(trideScene) { note($0) }
        // The camera the view draws through, before the step: tagged objects turn toward it this frame.
        pushViewport(onlyIfMoved: true)
        let result: TickResult
        do {
            let interval = signposts.beginInterval("tick")
            let start = DispatchTime.now().uptimeNanoseconds
            defer {
                signposts.endInterval("tick", interval)
                if countsTick { bridge?.countTick(nanoseconds: DispatchTime.now().uptimeNanoseconds - start) }
            }
            if dtMs == 0, frameExecutor != nil, Self.zeroStepFailure?() == true { throw ZeroStepFailed() }
            result = try trideScene.tick(dtMs: dtMs)
        } catch {
            note(TrideKitDiagnostic(kind: .runtime, subject: "tick", message: error.localizedDescription))
            deliverDiagnostics()
            return false
        }
        for diagnostic in result.diagnostics { note(evaluationDiagnostic(diagnostic)) }
        if let bridge, frameExecutor != nil { runExecutor(on: bridge) }
        adaptationFrameApplied()
        // After the tick's frame reached the view — the host reacts this frame.
        deliverSignals()
        return true
    }

    // MARK: - The tick off the main thread

    /// A wake of the tick loop. On the preparation queue (`.background`): the frame the queue
    /// finished is applied — its packet to the view, then its signals to the handlers — and the
    /// next tick is queued; a frame not finished yet keeps the picture, queues no second tick and
    /// hands its time to the next one (TickClock's cap of two steps). On the main thread: today's step.
    func wake(dtMs: Float) {
        guard frameExecutor != nil else {
            step(dtMs: dtMs)
            return
        }
        // The frame executor's `apply` has what the wake leaves of the display frame's share.
        inShare { step(dtMs: dtMs) }
    }

    private func step(dtMs: Float) {
        // The executor's first full frame is still to come: its own zero-time steps run, no time moves. The view
        // that waited for it gone, its pump went with it: the wait ends here, and the scene ticks unshown, unless
        // one who waited paused it.
        if executorSettle != nil {
            if attachedBridge == nil { continueExecutorSettle() }
            guard executorSettle == nil, isPlaying else {
                carriedMs = 0
                return
            }
        }
        guard tickMode == .background else {
            feedAdaptation(dtMs: dtMs)
            tickAndApply(dtMs: dtMs, countsTick: true)
            return
        }
        preparation.wakes += 1
        let playing = isPlaying
        if let frame = inFlight {
            guard frame.isDone else {
                // A standing scene's pack still under way is no late step of the loop.
                if !frame.standing {
                    preparation.unfinished += 1
                    bridge?.countStepLate()
                }
                carriedMs += dtMs
                return
            }
            inFlight = nil
            apply(frame)
            // A handler of the frame just shown may have paused the scene, moved its tick to the main
            // thread or shown it in a new view, whose first whole frame is waited for: no wake would
            // land a frame queued now.
            if playing && !isPlaying || tickMode != .background || executorSettle != nil { return }
        }
        let cap = 2 * (tickDriver?.maxStepMs ?? TickClock.maxFrameMs)
        let step = min(dtMs + carriedMs, cap)
        carriedMs = 0
        // The adaptive-load feed is this tick's input: before the seal.
        feedAdaptation(dtMs: step)
        submit(dtMs: step)
    }

    /// Queue a tick: what every sound sounds like and the view's camera go to the inbox, the seal
    /// closes this tick's inputs (the main thread decides each input's tick), the queue ticks and prepares the packet.
    private func submit(dtMs: Float) {
        tickCount += 1
        audio.hear(trideScene) { note($0) }
        pushViewport(onlyIfMoved: true)
        do {
            try trideScene.sealInputs()
        } catch {
            note(TrideKitDiagnostic(kind: .runtime, subject: "sealInputs", message: error.localizedDescription))
        }
        let frame = PreparedFrame(dtMs: dtMs)
        let job = prepareJob(frame)
        inFlight = frame
        ScenePreparation.queue.async { job.run() }
    }

    /// What a queue needs for `frame` of this scene, a tick of the loop or a step of the wait alike.
    private func prepareJob(_ frame: PreparedFrame) -> PrepareJob {
        PrepareJob(frame: frame, core: trideScene, signals: signals, executor: frameExecutor)
    }

    /// A step for the next portion of the executor's full frame, on the build queue
    /// (`ScenePreparation.buildQueue`, below the shown scenes' ticks), applied by `applySettleStep`. The
    /// scene is packed as it stands: no time, no input, no event. `ticks`: the core has not ticked for the
    /// frame yet, or the tick for it failed — a zero-time tick, what every sound sounds like, the view's
    /// camera and the inputs so far sealed for it here, as for a tick of the loop, its signals held as the
    /// attach's.
    func queueSettleStep(ticks: Bool) -> PreparedFrame {
        let hold = Self.zeroStepHold, failure = Self.zeroStepFailure
        if !ticks, let executor = frameExecutor {
            let frame = PreparedFrame(dtMs: 0, standing: true)
            let core = trideScene
            ScenePreparation.buildQueue.async {
                if hold?() == true { frame.finishEmpty() } else { frame.packStill(core: core, executor: executor) }
            }
            return frame
        }
        tickCount += 1
        audio.hear(trideScene) { note($0) }
        pushViewport(onlyIfMoved: true)
        // A step a test holds or fails ticks nothing, and the core keeps a seal for its tick: a call that
        // lands state at once (`resume`, `reset`, `advance`) would wait 5 s for one that never comes.
        // Unsealed, the inputs so far land with the tick whenever it runs.
        if hold == nil && failure == nil {
            do {
                try trideScene.sealInputs()
            } catch {
                note(TrideKitDiagnostic(kind: .runtime, subject: "sealInputs", message: error.localizedDescription))
            }
        }
        let frame = PreparedFrame(dtMs: 0)
        let job = prepareJob(frame)
        ScenePreparation.buildQueue.async {
            if failure?() == true {
                frame.fail(ZeroStepFailed())
            } else if hold?() == true {
                frame.finishEmpty()
            } else {
                job.run()
            }
        }
        return frame
    }

    /// A finished step of a full frame on the bridge: what it tells the app, then the executor's packet
    /// (prepared on the queue). `false`: it failed.
    func applySettleStep(_ frame: PreparedFrame, on bridge: FilamentBridge) -> Bool {
        hearStep(frame)
        guard frame.packed || frame.result != nil else {
            // The executor counts its 10 s for a frame's rest between its `apply`s (R7).
            applyExecutor(on: bridge)
            return false
        }
        frameRestDue = false
        if frame.ticked {
            executorSettle?.owesTick = false
            executorRest?.owesTick = false
        }
        applyExecutor(on: bridge)
        return true
    }

    /// What a finished step tells the app, its picture apart: a tick took the inputs and the core says each
    /// thing once, so this is due with or without a view to draw the step in. A new view asks for a full
    /// frame, which draws what is dropped here.
    func hearStep(_ frame: PreparedFrame) {
        guard !frame.standing else {
            noteStanding(frame)
            return
        }
        heldSignals += frame.signals
        noteTick(of: frame)
    }

    /// The problems of a frame the queue finished: its tick's failure or diagnostics, the executor's.
    private func noteTick(of frame: PreparedFrame) {
        if let result = frame.result {
            for diagnostic in result.diagnostics { note(evaluationDiagnostic(diagnostic)) }
        } else {
            note(TrideKitDiagnostic(
                kind: .runtime, subject: "tick", message: frame.failure?.localizedDescription ?? "no tick result"))
        }
        noteProblems(frame.problems)
    }

    /// A frame the queue finished, on the view — the core is idle meanwhile (nothing is queued
    /// until this returns). The tick's signals reach the handlers after its packet reached the
    /// view (the frame that shows them).
    private func apply(_ frame: PreparedFrame) {
        guard !frame.standing else {
            applyStanding(frame)
            return
        }
        defer { packAfterLanding() }
        let start = DispatchTime.now().uptimeNanoseconds
        preparation.applied += 1
        preparation.tickNs += frame.tickNs
        preparation.packNs += frame.packNs
        bridge?.countTick(nanoseconds: frame.tickNs)
        noteTick(of: frame)
        guard frame.result != nil else {
            deliverSignals(frame.signals)
            return
        }
        if let bridge, frameExecutor != nil {
            // The queue prepared the packet after its tick (`PrepareJob`).
            executorRest?.owesTick = false
            applyExecutor(on: bridge)
        }
        preparation.applyNs += DispatchTime.now().uptimeNanoseconds - start
        deliverSignals(frame.signals)
        adaptationFrameApplied()
    }

    /// The frame in flight, waited for and applied now — before a synchronous step (`tickOnce`,
    /// `advance`, `reset`), `pause`, `pick`, a new bridge, a mode change — what follows sees the core
    /// and the view in the same state.
    func settleFrame() {
        landSettleStep()
        guard let frame = inFlight else { return }
        inFlight = nil
        let start = DispatchTime.now().uptimeNanoseconds
        frame.wait()
        preparation.settleWaitNs += DispatchTime.now().uptimeNanoseconds - start
        apply(frame)
    }

    /// A frame is being prepared (tests: hold the next wake until it is done).
    @_spi(TrideTesting) public var hasFrameInFlight: Bool { inFlight != nil }

    /// Wait for the frame in flight without applying it — the next wake applies it (tests).
    @_spi(TrideTesting) public func waitForFrameInFlight() { inFlight?.wait() }

    /// One wake of the tick loop with `dtMs`, as the display link makes it (tests, a host's own loop).
    @_spi(TrideTesting) public func wakeOnce(dtMs: Float) {
        TrideKitThreadRule.requireMain()
        wake(dtMs: dtMs)
    }

    /// The background tick's counters since load: wakes, frames applied, wakes that found the frame
    /// unfinished, and ms the queue ticked and prepared packets, the main thread applied and waited, the frame executor's `apply` calls, and ms: the longest call that applied it and
    /// all such calls of one display frame on the main thread, the share a frame has; all TrideKit's work of
    /// one display frame there, its longest draw and the attach (tests, measuring hosts).
    @_spi(TrideTesting) public func preparationReport() -> [String: Double] {
        let ms = { (ns: UInt64) in Double(ns) / 1e6 }
        let parts = mainBook.parts.map { ("executorPart.\($0)", $1 * 1000) }
        return [
            "wakes": Double(preparation.wakes), "applied": Double(preparation.applied),
            "unfinished": Double(preparation.unfinished),
            "queueTickMs": ms(preparation.tickNs), "queuePackMs": ms(preparation.packNs),
            "applyMs": ms(preparation.applyNs), "settleWaitMs": ms(preparation.settleWaitNs),
            "executorApplies": Double(executorApplies),
            "executorCallMs": frameShare.longestCall * 1000, "executorFrameMs": frameShare.longestFrame * 1000,
            "executorShareMs": frameShare.whole * 1000,
            "executorMainFrameMs": mainBook.longestFrame * 1000, "executorDrawMs": mainBook.longestDraw * 1000,
            "executorAttachMs": mainBook.attach * 1000,
        ].merging(parts) { $1 }
    }

    /// The frames of the view the scene is shown in, counted since that view took the scene: drawn,
    /// skipped by Filament because the GPU was behind, display periods the main thread came late by,
    /// wakes the background step was not ready for, the GPU time of the last frame Filament timed, the
    /// frames it timed with their GPU time added up, the scene's ticks with the core's time in them, and
    /// the dynamic resolution scale. `nil` while no view shows the scene (its view went). The counters
    /// only grow: take the difference of two reads over the window you want (the mean GPU time of a
    /// frame is the difference of `gpuMillisTotal` over that of `gpuFramesTimed`), and lower quality
    /// (`pixelScale`, `preferredFPS`, render knobs) when `framesDroppedByGpu` (the GPU is behind) or
    /// `vsyncsMissed` (the main thread is) grow, or turn on dynamic resolution and let Filament do it.
    /// Not on `gpuMillis`: the GPU's clock follows the load, so the time falls when the GPU speeds up,
    /// and with several views on the screen the one drawn second counts its neighbour's work too (do
    /// not add the views' numbers). Dynamic resolution reads the same time: use it on a screen with one
    /// playing scene, the others paused.
    public func frameStats() -> TrideFrameStats? {
        TrideKitThreadRule.requireMain()
        guard let bridge, !bridge.isDisposed else { return nil }
        let counts = bridge.frameCounts
        let scale = bridge.lastDynamicResolutionScale
        let refresh = bridge.displayRefreshRate > 0 ? bridge.displayRefreshRate : 60
        let adaptation = adaptationStats
        return TrideFrameStats(
            framesDrawn: Int(counts.framesDrawn),
            framesDroppedByGpu: Int(counts.framesDroppedByGpu),
            vsyncsMissed: Int(counts.vsyncsMissed),
            stepsLate: Int(counts.stepsLate),
            gpuMillis: bridge.lastGpuFrameMilliseconds?.doubleValue,
            targetFrameMillis: 1000 * Double(bridge.frameInterval) / refresh,
            resolutionScaleX: Float(scale.width),
            resolutionScaleY: Float(scale.height),
            adaptationLevel: adaptation.level,
            adaptationReason: adaptation.reason,
            bottleneck: adaptation.bottleneck,
            gpuFramesTimed: Int(counts.gpuFramesTimed),
            gpuMillisTotal: counts.gpuFramesTimed > 0 ? Double(counts.gpuNanosecondsTotal) / 1e6 : nil,
            ticks: Int(counts.ticks),
            tickMillis: Double(counts.tickNanoseconds) / 1e6
        )
    }

    /// Queue a problem for `subscribeDiagnostics` and log it — each `(kind, subject, message)` once per
    /// scene: a binding that fails every step is reported once, not sixty times a second.
    /// The core's notices are in the log already (`CoreNotices.pull`): `logged` keeps them out of it.
    /// `again`: a problem whose own rule says when it is told once (`FirstShowStall`), not the scene's.
    func note(_ diagnostic: TrideKitDiagnostic, logged: Bool = true, again: Bool = false) {
        guard reportedDiagnostics.insert(diagnostic.description).inserted || again else { return }
        if logged { TrideLog.warning("Diagnostics", diagnostic.description) }
        pendingDiagnostics.append(diagnostic)
    }

    /// Hand the pending problems to the handlers, the core's new notices first taken and queued — after
    /// each tick and failed call, outside any runtime call.
    func deliverDiagnostics() {
        CoreNotices.pull()
        let core = CoreNotices.since(coreNoticeCursor)
        coreNoticeCursor = core.next
        for message in core.notices { note(CoreNotices.diagnostic(message), logged: false) }
        let ready = pendingDiagnostics
        pendingDiagnostics.removeAll()
        // The handlers as they are now: one subscribed by a handler got the notices so far already
        // (`subscribeDiagnostics`), so it must not get this batch's again.
        let handlers = diagnosticHandlers
        for diagnostic in ready {
            for entry in handlers where diagnosticHandlers.contains(where: { $0.id == entry.id }) {
                entry.handler(diagnostic)
            }
        }
    }

    func makeSubscription() -> TrideKitSubscription {
        defer { nextSubscriptionId += 1 }
        return TrideKitSubscription(id: nextSubscriptionId)
    }

    /// Hand this tick's scene signals to the handlers, in the runtime's order. One loop tells them all: when
    /// a handler steps the scene, every handler hears the signal at hand and the rest of its step before the new
    /// step's; when it resets the scene, the signal at hand, then the new life. The handlers of one signal are a
    /// snapshot, so a handler may unsubscribe (itself or others) while being called.
    private func deliverSignals(_ raised: [SceneSignal]? = nil) {
        // Queued before the problems are told: their handler may step or reset the scene too.
        untold += heldSignals + (raised ?? signals.drain())
        heldSignals.removeAll()
        deliverDiagnostics()
        guard !telling else { return }
        telling = true
        defer { telling = false }
        while !untold.isEmpty {
            switch untold.removeFirst() {
            case .event(let event):
                for entry in eventHandlers { entry.handler(event) }
            case .stateChange(let change):
                for entry in stateHandlers { entry.handler(change) }
            }
        }
    }
}

/// What the background tick did (`TrideKitScene.preparationReport`).
struct PreparationCounters {
    var wakes = 0
    var applied = 0
    var unfinished = 0
    var tickNs: UInt64 = 0
    var packNs: UInt64 = 0
    var applyNs: UInt64 = 0
    var settleWaitNs: UInt64 = 0
}

@available(iOS 17.0, macCatalyst 17.0, *)
func evaluationDiagnostic(_ diagnostic: EvalDiagnostic) -> TrideKitDiagnostic {
    let suggestion = diagnostic.suggestion.map { " — \($0)" } ?? ""
    return TrideKitDiagnostic(
        kind: .evaluation,
        subject: diagnostic.pointer,
        message: "\(diagnosticKindName(diagnostic.kind)): \(diagnostic.message)\(suggestion)"
    )
}

@available(iOS 17.0, macCatalyst 17.0, *)
private func diagnosticKindName(_ kind: EvalDiagnosticKind) -> String {
    switch kind {
    case .unknownIdentifier:
        return "UnknownIdentifier"
    case .unknownFunction:
        return "UnknownFunction"
    case .typeMismatch:
        return "TypeMismatch"
    case .arityMismatch:
        return "ArityMismatch"
    case .arrayLengthMismatch:
        return "ArrayLengthMismatch"
    case .domainError:
        // `sqrt(-1)`, `mod(x, 0)` — a built-in outside its domain.
        return "DomainError"
    case .generator:
        // A procedural generator failed to evaluate (grammar / budget).
        return "Generator"
    }
}

/// Thrown by `TrideKitScene.validateBindings(_:)` when the loaded
/// `.trd` manifest does not declare one or more of the bindings /
/// triggers the host requires: a designer-authored scene must conform to
/// the host's binding contract or fail loudly.
public struct MissingBindingsError: LocalizedError, Equatable {
    /// Binding/trigger names the host requires but the manifest does
    /// not declare. Order preserved from the host's `required` list.
    public let missing: [String]
    /// All bindings the manifest *did* declare — surfaced so the
    /// error UI can hint at near-misses ("you wrote `progres`, did
    /// you mean `progress`?").
    public let declared: [String]

    public var errorDescription: String? {
        let missingList = missing.joined(separator: ", ")
        let declaredList = declared.isEmpty ? "(none)" : declared.joined(separator: ", ")
        return "Scene is missing required bindings: \(missingList). Declared: \(declaredList)."
    }
}

/// A view could not build the scene: the runtime handed it no frames. `reason` is the
/// runtime's words; the scene itself stays usable (its state, bindings and signals).
public struct TrideKitSceneNotBuiltError: LocalizedError, Equatable {
    public let reason: String

    public var message: String { "scene not built: \(reason)" }

    public var errorDescription: String? { message }
}

#endif  // canImport(TrideKitFilamentBridge): a host without the bridge (macOS) gets TrideCore only
