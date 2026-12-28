/// The scene's frame prepared off the main thread: the tick and its packet, checked and laid out for the
/// GPU — made on one serial queue per process, applied to the view on the main thread one display frame
/// later.
///
/// ## Public API
/// - `TrideKitTickMode` — `.background` (the default) or `.mainThread` (the tick in the same wake).
///
/// ## Internal API
/// - `ScenePreparation.queue` / `buildQueue` — the ticks of every scene of the process; the zero-time
///   steps of a first full frame, below them.
/// - `PrepareJob` — what a queue runs for one frame; `PreparedFrame` — that frame, self-contained: the
///   result, the signals the tick raised, the executor's problems; `wait()` blocks until it is done.
///
/// ## Non-obvious constraints
/// - The queue touches the core and the executor's `prepare` only: never a Filament object or the view.
/// - The main thread applies a frame before it queues the next tick (`TrideKitScene.wake`).
/// - `seal_inputs` on the main thread decides the tick an input lands in; the thread changes no result.

import Foundation

#if canImport(TrideCore)
import TrideCore
#endif

/// Which thread ticks a scene.
public enum TrideKitTickMode: Sendable, Equatable {
    /// The tick on TrideKit's preparation queue; the frame reaches the view one
    /// display frame after the wake that queued it. The default.
    case background
    /// The tick on the main thread, shown in the same wake — TrideKit before 0.19.0. Kept as a way
    /// back (`TrideKitScene.defaultTickMode`); a later release removes it and says so in its notes.
    case mainThread
}

#if canImport(TrideKitFilamentBridge)
import TrideKitFilamentBridge

/// The process's one preparation queue.
enum ScenePreparation {
    static let queue = DispatchQueue(label: "studio.tride.kit.scene-prepare", qos: .userInteractive)
    /// The build's zero-time steps (the executor's first full frame), one at a time per process, below
    /// the shown scenes' ticks: those never wait for a build.
    static let buildQueue = DispatchQueue(label: "studio.tride.kit.scene-build", qos: .userInitiated)
}

/// What the queue needs for one frame. The core serialises every call with its own lock, the signal
/// inbox with its own.
struct PrepareJob: @unchecked Sendable {
    let frame: PreparedFrame
    let core: TrideScene
    let signals: SceneSignalInbox
    /// The scene's frame executor: its packet prepared here, after the tick packed it; nil without a view.
    let executor: FilamentFrameExecutor?

    func run() {
        frame.prepare(core: core, signals: signals, executor: executor)
    }
}

/// One tick prepared on the queue — self-contained: applying it on the main thread asks the core
/// nothing.
final class PreparedFrame: @unchecked Sendable {
    let dtMs: Float
    /// A standing scene's packet (`packStill`): no tick made it.
    let standing: Bool
    /// The core packed the standing scene; `false`: it never ticked, its first tick packs it.
    private(set) var packed = false
    /// The core ticked: neither a pack, nor a step a test held or failed.
    private(set) var ticked = false
    private let done = DispatchGroup()
    private let lock = NSLock()
    private var finished = false
    // Written on the queue before `finish`, read on the main thread after `wait` / `isDone`.
    private(set) var result: TickResult?
    private(set) var failure: Error?
    private(set) var signals: [SceneSignal] = []
    /// The problems the core made of what the executor failed to draw, in this frame's packing.
    private(set) var problems: [TrideFrameProblem] = []
    /// Queue time of the tick and of the packet's preparing, ns.
    private(set) var tickNs: UInt64 = 0
    private(set) var packNs: UInt64 = 0

    init(dtMs: Float, standing: Bool = false) {
        self.dtMs = dtMs
        self.standing = standing
        done.enter()
    }

    var isDone: Bool { lock.withLock { finished } }

    /// Block until the queue finished it.
    func wait() { done.wait() }

    /// `body` on the main queue once it is done.
    func whenDone(_ body: @escaping @Sendable () -> Void) { done.notify(queue: .main, execute: body) }

    /// Done without a tick: `error` is its failure (a step a test fails).
    func fail(_ error: Error) {
        failure = error
        lock.withLock { finished = true }
        done.leave()
    }

    /// Done with nothing moved and no packet, no failure either (a step a test holds back).
    func finishEmpty() {
        if standing { packed = true } else { result = TickResult(diagnostics: []) }
        lock.withLock { finished = true }
        done.leave()
    }

    /// The scene as it stands packed without time for `executor`, on the preparation queue: no tick,
    /// no event, no write of the scene.
    func packStill(core: TrideScene, executor: FilamentFrameExecutor) {
        do {
            if TrideKitScene.standingPackFailure?() == true { throw StandingPackFailed() }
            packed = try core.framePackStill()
            if packed { _ = executor.prepare() }
        } catch {
            failure = error
        }
        // The core tells each once, in the packing that made it: a standing scene has no tick to tell it later.
        problems = (try? core.frameProblems()) ?? []
        lock.withLock { finished = true }
        done.leave()
    }

    /// The tick and its packet, on the preparation queue.
    func prepare(core: TrideScene, signals inbox: SceneSignalInbox, executor: FilamentFrameExecutor?) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        do {
            let tick = try core.tick(dtMs: dtMs)
            ticked = true
            let t1 = DispatchTime.now().uptimeNanoseconds
            tickNs = t1 - t0
            // The listeners fired during the tick, on this thread: they are this frame's.
            signals = inbox.drain()
            if let executor {
                _ = executor.prepare()
                problems = (try? core.frameProblems()) ?? []
            }
            result = tick
            packNs = DispatchTime.now().uptimeNanoseconds - t1
        } catch {
            failure = error
            signals = inbox.drain()
            if executor != nil { problems = (try? core.frameProblems()) ?? [] }
        }
        lock.withLock { finished = true }
        done.leave()
    }
}

#endif
