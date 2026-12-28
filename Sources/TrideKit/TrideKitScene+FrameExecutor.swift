/// The scene drawn by the frame executor: the core packs a frame packet at every tick,
/// the bridge's C++ executor carries it out.
///
/// ## Non-obvious constraints
/// - A core built without the frame channel, a channel the core refuses or a bridge without Filament
///   draw nothing: the load throws, one diagnostic says why.
/// - The first portion of the full frame, the resource records alone, is applied as the channel opens.
/// - The tick queue prepares the packet after its tick (`PrepareJob`), the main thread applies it. The packet
///   draws the environment and the render settings too; the host tells the frame's alpha alone.
/// - The attach waits for no first full frame: a zero-time tick, then packs of the scene as it stands run on the
///   build queue and are applied here in shares; the pump brings resources (R6). The view draws nothing new until
///   the frame is whole and the core has answered what the executor told it, or its 10 s for the rest are over
///   (`stalled`, R7, `ExecutorRest`). An executor that ended is replaced once a show (`streamRefused`).
/// - A standing scene is packed, not ticked, whatever its executor asks for: no time, no input, no event. Only
///   a tick that failed is made again (`owesTick`). Its first whole frame ends with one more pack: the app
///   hears what the load could not draw before the frame shows and `onLoaded`.
/// - While a step runs, nothing here waits for the core's lock, a new render knob neither. A step ticked has taken the app's inputs: its
///   view gone, its picture goes too, what it tells the app does not (`hearStep`).
/// - In the background nothing is applied (`held`, the bridge's one door): the show and the rest stand, the app's
///   own steps stay in the executor and the core, and the pump brings it all on the way back.
/// - `apply` gets what its call has left of the display frame's share (`FrameShare`, `inShare`); a call
///   the app waits for has no limit. Answers the share had no room for (`more`) come a frame later.

import Foundation
import QuartzCore

#if canImport(TrideCore)
import TrideCore
#endif

/// When the app hears that the rest of a first show does not come (R7): once a show, when the
/// executor's `stalled` rises. A new show may tell again: `load`, `reset`, a full frame asked for, and
/// a full frame the core begins by itself after a whole one. A `stalled` that stays up across it is the
/// old frame's, told already.
struct FirstShowStall: Equatable {
    private var told = false
    private var stalled = false

    /// A new first show begins.
    mutating func newShow() { told = false }

    /// The executor's word after an `apply`: whether the app hears it now.
    mutating func tells(stalled now: Bool, ready: Bool) -> Bool {
        defer { stalled = now }
        // A whole frame ends its show: what comes not whole after it is another's.
        if ready { told = false }
        guard now, !ready, !stalled, !told else { return false }
        told = true
        return true
    }
}

#if canImport(TrideKitFilamentBridge)
import TrideKitFilamentBridge

/// The wait for the executor's first full frame (`TrideKitScene.beginExecutorSettle`): the step on the
/// queue, whether a step brought no packet, who waits for the frame.
@MainActor
final class ExecutorSettle {
    enum Phase {
        /// The frame is not whole yet.
        case waiting
        /// It is, and a last step packs what the load could not draw, for the app to hear.
        case closing
        /// That step is applied: the app hears the problems and the frame shows in the next turn.
        case closed
    }
    var phase = Phase.waiting
    /// The core has not ticked for this view yet: the next step is a zero-time tick, the ones after it packs.
    var owesTick = true
    var step: PreparedFrame?
    /// An `apply` carried a packet out since the step was queued: the pump's may take the step's.
    var carried = false
    /// The executor told the core something since the last step was queued (`needsPack`): what stands in for a
    /// material or a picture it refused is in the step after.
    var told = false
    /// Steps queued with the frame whole, for the core's answers.
    var answers = 0
    /// The last step brought no packet: the next one is queued no sooner (`CACurrentMediaTime`).
    var nextStepAt = 0.0
    /// A look again is queued (`settlePollSeconds`, `nextStepAt`).
    var polling = false
    var onWhole: [@MainActor () -> Void] = []
}

/// How the executors of one show fared (`TrideKitScene.streamRefused`): one whose stream is refused for good is
/// replaced once, the next one is not.
struct ExecutorShow {
    /// The second executor of the show draws.
    var replaced = false
    /// The app heard that the scene is not drawn any more.
    var ended = false
    /// A whole frame of this executor was shown; of the one before it.
    var whole = false
    var wholeBefore = false
}

/// The rest of a full frame that does not come by itself: the executor stopped waiting for it, or a tick
/// that was to pack it failed (`TrideKitScene.continueExecutorRest`).
@MainActor
final class ExecutorRest {
    /// No tick succeeded since the one that failed: the executor's `ready` is of the frame before it, and
    /// the steps are zero-time ticks; packs otherwise.
    var owesTick = false
    /// A portion came whose resources are on their way: the next step is due once they are in.
    var waitsForResources = false
    /// The step on the build queue.
    var step: PreparedFrame?
    /// When the next one is due (`CACurrentMediaTime`).
    var due: Double

    init(due: Double) { self.due = due }
}

/// How a zero-time step a test fails ends (`TrideKitScene.zeroStepFailure`).
struct ZeroStepFailed: LocalizedError {
    var errorDescription: String? { "the step's tick was failed by a test" }
}

/// How a standing scene's pack a test fails ends (`TrideKitScene.standingPackFailure`).
struct StandingPackFailed: LocalizedError {
    var errorDescription: String? { "the pack was failed by a test" }
}

extension TrideKitScene {
    /// The synchronous wait: the longest sleep for a byte on its way from the background queue before `apply`.
    nonisolated static let settleAnswerMilliseconds: UInt32 = 50
    /// The synchronous wait, no answer on its way: the sleep before the next look at the uploads.
    nonisolated static let settleUploadMilliseconds: UInt32 = 1
    /// While the first full frame waits with no answer on its way, the executor waits for its uploads
    /// to reach the GPU, which comes back with no answer to pump on: the wait looks again this soon.
    nonisolated static let settlePollSeconds = 0.008

    /// How many answers of the core a first show waits for: a stand-in may fail in its turn, and an executor that
    /// refuses something in every packet would hold the picture before for good.
    nonisolated static let mostAnswers = 4

    /// A full frame's late rest, the scene standing: one step this often (R7).
    nonisolated static let restStepSeconds = 1.0
    /// The problem of a first frame whose rest did not come in the executor's 10 s (R7): the executor's
    /// code, the same on every host, and its words (`tride_exec.h` through the bridge).
    nonisolated static var firstFrameStalledCode: String { FilamentFrameStalledCode }
    nonisolated static var firstFrameStalledMessage: String { FilamentFrameStalledWords }

    /// Tests: asked on the build queue before each step of a full frame, a tick or a pack; `true`: the step
    /// succeeds, does nothing and brings no packet, as a core that packs no rest of its frame; nil: none.
    @_spi(TrideTesting) nonisolated(unsafe) public static var zeroStepHold: (@Sendable () -> Bool)?

    /// Tests: asked before each zero-time tick of a full frame (on the build queue, before
    /// `zeroStepHold`) and before a tick of no time on the main thread; `true`: the tick fails, as a
    /// core that throws; nil: none.
    @_spi(TrideTesting) nonisolated(unsafe) public static var zeroStepFailure: (@Sendable () -> Bool)?

    /// Tests: asked before each pack of a standing scene, on the thread that makes it; `true`: it fails,
    /// as a core that throws; nil: none.
    @_spi(TrideTesting) nonisolated(unsafe) public static var standingPackFailure: (@Sendable () -> Bool)?

    /// Tests: called on the background queue before each read of the file's bytes the executor asked
    /// for, with its kind (0 a picture, 3 a package) — a host slow to answer, or silent; nil: none.
    @_spi(TrideTesting) nonisolated(unsafe) public static var resourceReadHold: (@Sendable (Int) -> Void)?

    /// Build the scene in `bridge`: its executor opened, the resource portion applied.
    func loadThroughExecutor(into bridge: FilamentBridge) throws {
        let began = CACurrentMediaTime()
        mainBook = MainBook()
        defer { mainBook.attached(CACurrentMediaTime() - began) }
        // The first portion's `apply` gets what the opening has left of one share.
        var failure: Error?
        inShare {
            do { try openExecutor(into: bridge) } catch { failure = error }
        }
        guard let failure else { return }
        note(TrideKitDiagnostic(kind: .load, subject: "scene", message: failure.localizedDescription))
        throw failure
    }

    private func openExecutor(into bridge: FilamentBridge) throws {
        let opened = CACurrentMediaTime()
        let port: UInt64
        do {
            port = try trideScene.framePort()
        } catch {
            throw TrideKitSceneNotBuiltError(reason: error.localizedDescription)
        }
        var builtIns: [NSNumber: String] = [:]
        for b in frameBuiltIns() { builtIns[NSNumber(value: b.id)] = b.name }
        let store = hostImages
        frameExecutor = try bridge.loadFrameExecutor(
            port: port, functions: frameFunctions(), builtIns: builtIns,
            resolve: Self.frameResolver(trideScene, bundles: materialBundles) { [weak self] problems in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        problems.forEach { self?.note($0) }
                        self?.deliverDiagnostics()
                    }
                }
            },
            photo: { name, revision, width, height in
                guard let picture = store.picture(for: HostImageKey(name: name, revision: revision)) else {
                    return nil
                }
                width.pointee = UInt32(picture.width)
                height.pointee = UInt32(picture.height)
                return picture.pixels
            })
        executorView = bridge
        frameApplied = FilamentFrameApplied()
        executorHeld = false
        // Before the first portion: the first frame is drawn with the knobs.
        giveKnobs()
        // One more executor of the show has the pump of the one before, which may be what runs now.
        if !executorShow.replaced { followPump(of: bridge) }
        bridge.setFrameExecutorPaused(!isPlaying)
        // The first portion of the full frame, the resource records packed with no time moving, applied
        // at once: the executor's questions go out before the environment and the first tick (here on
        // the main thread, where the attach runs).
        frameRestDue = false
        mainBook.part("open", CACurrentMediaTime() - opened)
        do {
            if try timed("pack", { try trideScene.framePackResources() }) {
                timed("first apply") { runExecutor(on: bridge) }
                frameRestDue = true
            }
        } catch {
            note(TrideKitDiagnostic(
                kind: .runtime, subject: "frameExecutor",
                message: "the resource portion was not packed: \(error.localizedDescription)"))
        }
    }

    private func followPump(of bridge: FilamentBridge) {
        // The bridge's pump applies a waiting executor here, ticks or none. A frame in flight: the
        // executor's slot may already hold its packet, prepared after its tick on the queue; its wake
        // applies it with the frame's signals, and the answers with it. The pump then
        // only comes back, in case that frame brings no `apply`.
        bridge.frameExecutorPump = { [weak self, weak bridge] in
            MainActor.assumeIsolated {
                guard let self, let bridge else { return }
                guard !self.hasFrameInFlight else {
                    bridge.pumpFrameExecutorLater()
                    return
                }
                // The display frame's share is used up: the next frame's.
                let wait = self.frameShare.wait(at: CACurrentMediaTime())
                guard wait == 0 else {
                    bridge.pumpFrameExecutor(in: wait)
                    return
                }
                self.inShare {
                    // A finished step of a full frame goes first: what it tells the app before its packet. Not before
                    // the packet the background held: that one is older.
                    let landing = !self.executorHeld
                        && (self.executorSettle?.step?.isDone == true || self.executorRest?.step?.isDone == true)
                    if !landing { self.applyExecutor(on: bridge) }
                    self.continueExecutorSettle()
                    self.continueExecutorRest(on: bridge)
                }
            }
        }
    }

    /// The bytes the executor asks for that the scene's file holds, on a background queue (so not the
    /// main actor's): kind 0 an archive picture by `manifest.images` position + 1, kind 2 the KTX of an
    /// environment's map (`environmentMap`), kind 3 a graph package by its hash, a package with its
    /// precompiled Metal library where this device loads one. A library that is there and cannot be read is
    /// `told`; the archive's package is compiled on the device in its place.
    nonisolated private static func frameResolver(
        _ core: TrideScene, bundles: [Bundle], told: @escaping @Sendable ([TrideKitDiagnostic]) -> Void
    ) -> @Sendable (Int, Int, String) -> Data? {
        return { kind, ident, name in
            resourceReadHold?(kind)
            if kind == 2 { return environmentMap(name, core: core) }
            guard kind >= 0, ident >= 0,
                  let bytes = core.resourceBytes(kind: UInt32(kind), id: UInt32(ident), name: name)
            else { return nil }
            guard kind == 3 else { return bytes }
            do {
                return try PrecompiledMaterials.package(for: bytes, in: bundles) ?? bytes
            } catch {
                told(unreadableLibrary(ofPackage: name, core: core, error: error))
                return bytes
            }
        }
    }

    /// One problem for each material and family the package with hash `package` draws.
    nonisolated private static func unreadableLibrary(
        ofPackage package: String, core: TrideScene, error: Error
    ) -> [TrideKitDiagnostic] {
        core.materialGraphSlugs().flatMap { slug in
            ["mesh", "generated", "instanced"].filter { core.materialGraph(slug: slug, family: $0)?.hash == package }.map {
                TrideKitDiagnostic(
                    kind: .load, subject: slug,
                    message: "node material (\($0)): precompiled Metal library unreadable (\(error.localizedDescription)) — compiled on the device")
            }
        }
    }

    /// The KTX a packet names: `preset/<name>_{ibl,skybox}.ktx` from TrideKit's bundled presets, any
    /// other the scene's file holds (`assets/ibl/<uid>_{ibl,skybox}.ktx`). One nobody has is the
    /// core's scene problem (`frameProblems`).
    nonisolated static func environmentMap(_ name: String, core: TrideScene) -> Data? {
        guard name.hasPrefix("preset/") else { return core.resourceBytes(kind: 2, id: 0, name: name) }
        for preset in TrideEnvironmentPreset.allCases {
            if name == "preset/\(preset.iblResourceName).ktx" { return TrideEnvironmentPresetLoader.iblData(preset) }
            if name == "preset/\(preset.skyboxResourceName).ktx" { return TrideEnvironmentPresetLoader.skyboxData(preset) }
        }
        return nil
    }

    /// Whether the frame has alpha, the core's word (static per scene): the view's surface is made for
    /// it before the first packet comes.
    func tellFrameAlpha(to bridge: FilamentBridge) {
        bridge.frameTransparent = trideScene.drawsTransparent()
    }

    /// The host's render knobs are the core's: it lays them over the scene in its next packet.
    private func giveKnobs() {
        do {
            try trideScene.setRenderOverrides(overrides: renderOverrides ?? TrideRenderOverrides())
        } catch {
            note(TrideKitDiagnostic(kind: .runtime, subject: "renderOverrides", message: error.localizedDescription))
        }
    }

    /// Knobs that moved: a playing scene's next tick packs them, a standing one is packed for them.
    func handKnobsToCore() {
        giveKnobs()
        packDue = true
        guard let bridge, !bridge.isDisposed else { return }
        watchDynamicResolution(on: bridge)
        packStanding()
    }

    /// A standing scene needs a packet and no tick is coming (a knob moved, or the executor has a word
    /// for the core: `needsPack`): packed as it is — no tick, no event, no write of the scene — on the
    /// queue of its ticks, applied in a share once done; here when the app ticks on this thread. A
    /// first frame still awaited packs by its own steps, the last of them after it is whole (R8).
    func packStanding() {
        guard let bridge, !bridge.isDisposed, bridge === executorView, let executor = frameExecutor, !isPlaying,
              executorSettle == nil, executorRest == nil else { return }
        guard inFlight == nil else {
            packAgain = true
            return
        }
        packDue = false
        let frame = PreparedFrame(dtMs: 0, standing: true)
        let core = trideScene
        guard tickMode == .background else {
            frame.packStill(core: core, executor: executor)
            inShare { applyStanding(frame) }
            return
        }
        inFlight = frame
        ScenePreparation.queue.async { frame.packStill(core: core, executor: executor) }
        frame.whenDone { [weak self] in
            MainActor.assumeIsolated {
                self?.whenShareAllows {
                    // A step of the app's or a wake may have landed it already.
                    guard let self, self.inFlight === frame else { return }
                    self.settleFrame()
                }
            }
        }
    }

    /// A standing scene's packet on its view: no tick was made, so no statistic and no signal goes with it.
    func applyStanding(_ frame: PreparedFrame) {
        noteStanding(frame)
        if let bridge, !bridge.isDisposed, frameExecutor != nil {
            if frame.packed {
                applyExecutor(on: bridge)
            } else if frame.failure == nil {
                // Nothing packed: an `apply` would ask for the same pack again. The core packs nothing
                // before its first tick since the load or a reset, and a standing scene has none coming.
                stepForRest(on: bridge, owesTick: true)
            }
        }
        deliverDiagnostics()
        packAfterLanding()
    }

    /// The problems of a finished pack: its failure, the executor's.
    func noteStanding(_ frame: PreparedFrame) {
        if let failure = frame.failure {
            note(TrideKitDiagnostic(
                kind: .runtime, subject: "frameExecutor",
                message: "the standing scene was not packed: \(failure.localizedDescription)"))
        }
        noteProblems(frame.problems)
    }

    /// A pack asked for while a frame was in flight, which may have packed before it: made now it landed.
    func packAfterLanding() {
        guard packAgain else { return }
        packAgain = false
        queueStandingPack()
    }

    /// `packStanding` in the next turn, once however often it is asked for.
    private func queueStandingPack() {
        guard !packQueued else { return }
        packQueued = true
        DispatchQueue.main.async { [weak self] in
            self?.packQueued = false
            self?.packStanding()
        }
    }

    /// Prepare and apply the packet the tick just packed (the main-thread tick, `advance`).
    func runExecutor(on bridge: FilamentBridge) {
        // A tick packed: the rest of a full frame the resource portion began is in its packet.
        frameRestDue = false
        executorSettle?.owesTick = false
        executorRest?.owesTick = false
        _ = frameExecutor?.prepare()
        applyExecutor(on: bridge)
        noteProblems((try? trideScene.frameProblems()) ?? [])
    }

    /// `call` with what the display frame has left of its share, the executor's `apply` in it
    /// included; `unlimited`: the app waits for the whole of it. Inside another call: its share, unless
    /// `unlimited`. What the outermost call took is the frame's.
    func inShare(unlimited: Bool = false, _ call: () -> Void) {
        let outer = shareEnds
        let start = CACurrentMediaTime()
        shareEnds = unlimited ? FrameShare.noLimit : outer ?? start + frameShare.left(at: start)
        booked(call)
        shareEnds = outer
        guard outer == nil else { return }
        let end = CACurrentMediaTime()
        frameShare.charge(from: start, to: end)
        // What the call did after its last apply: the next one's budget ends that much before the share.
        if !unlimited, lastApplyEnd >= start { CallTail.process.took(end - lastApplyEnd) }
    }

    /// `call` counted in the display frame's work of TrideKit on the main thread (`MainBook`); nothing
    /// before a view built the scene.
    func booked<T>(_ call: () throws -> T) rethrows -> T {
        guard frameExecutor != nil else { return try call() }
        mainBook.begin(at: CACurrentMediaTime())
        defer {
            let now = CACurrentMediaTime()
            mainBook.end(at: now, frame: frameShare.begin(now), period: frameShare.period)
        }
        return try call()
    }

    /// `call`, a part of the build by `name` in the book.
    func timed<T>(_ name: String, _ call: () throws -> T) rethrows -> T {
        let began = CACurrentMediaTime()
        defer { mainBook.part(name, CACurrentMediaTime() - began) }
        return try call()
    }

    /// The view's draw of a display frame, in the book too.
    func bookedDraw(_ draw: () -> Void) {
        guard frameExecutor != nil else { return draw() }
        let began = CACurrentMediaTime()
        booked(draw)
        mainBook.drew(CACurrentMediaTime() - began)
    }

    /// `call` in the share of this display frame, or of a later one when this one's is used up.
    private func whenShareAllows(_ call: @escaping @MainActor () -> Void) {
        let wait = frameShare.wait(at: CACurrentMediaTime())
        guard wait > 0 else {
            inShare(call)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            MainActor.assumeIsolated { self?.whenShareAllows(call) }
        }
    }

    /// The display the scene's view is on began a frame at `timestamp` (`CACurrentMediaTime`'s clock);
    /// `refreshRate` sets how long the executor may hold the main thread in one.
    @_spi(TrideTesting) public func displayFrame(at timestamp: Double, refreshRate: Double) {
        frameShare.displayFrame(at: timestamp, refreshRate: refreshRate)
    }

    /// Apply the prepared packet and the resources it waits for, in what the call in progress has left
    /// of its share; a call without one has half a display frame of its own.
    func applyExecutor(on bridge: FilamentBridge) {
        booked { applyExecutorNow(on: bridge) }
    }

    private func applyExecutorNow(on bridge: FilamentBridge) {
        // `frameApplied` is this executor's word: the view before has another one's.
        guard bridge === executorView else { return }
        let start = CACurrentMediaTime()
        // The share is the call's: the apply leaves room for what the call does after it.
        let until = shareEnds.map { $0 == FrameShare.noLimit ? $0 : $0 - frameShare.tail } ?? start + frameShare.whole
        let applied = bridge.applyFrameExecutor(budgetMicroseconds: FrameShare.budget(until: until, now: start))
        guard !applied.held.boolValue else {
            executorHeld = true
            return
        }
        if executorHeld {
            executorHeld = false
            // What the core kept behind the packet that waited: a playing scene's next tick packs it.
            if !isPlaying {
                packDue = true
                queueStandingPack()
            }
        }
        executorApplies += 1
        frameApplied = applied
        let end = CACurrentMediaTime()
        lastApplyEnd = end
        if shareEnds == nil { frameShare.charge(from: start, to: end) }
        if streamRefused(on: bridge) { return }
        // Answers the share had no room for: the next frame's, not the pump's 100 ms.
        if frameApplied.more.boolValue { bridge.pumpFrameExecutor(in: frameShare.untilNextFrame(at: end)) }
        if frameApplied.packet != 0 { executorSettle?.carried = true }
        followRest(on: bridge)
        if frameApplied.needsPack.boolValue {
            // Kept for the end of a wait for a frame, which packs nothing beside its own steps.
            packDue = true
            executorSettle?.told = true
            queueStandingPack()
        }
        if frameApplied.refused > 0 {
            note(TrideKitDiagnostic(
                kind: .runtime, subject: "frameExecutor",
                message: "the frame executor refused \(frameApplied.refused) records (the core's notice names them)"))
        }
    }

    /// The executor ended, its stream refused for good: no packet draws any more. The first time in a show it
    /// makes room for one more on the same scene, which begins with a full frame (`true`); the second is the
    /// scene's problem. A lost engine is not this.
    private func streamRefused(on bridge: FilamentBridge) -> Bool {
        guard frameApplied.status == 5, !executorShow.ended else { return false }
        let refusal = "the renderer refused a part of the scene's data"
        guard !executorShow.replaced else {
            tellNotDrawn("\(refusal) twice")
            return false
        }
        TrideLog.warning("FrameExecutor", "\(refusal): the scene is drawn anew")
        do {
            try replaceExecutor(on: bridge)
            return true
        } catch {
            tellNotDrawn("\(refusal), and no other executor opened: \(error.localizedDescription)")
            return false
        }
    }

    /// Once a show, though a show before may have said the same.
    private func tellNotDrawn(_ why: String) {
        executorShow.ended = true
        note(TrideKitDiagnostic(
            kind: .runtime, subject: "frameExecutor", message: "the scene is not drawn any more: \(why)",
            code: "runtime"), again: true)
        DispatchQueue.main.async { [weak self] in self?.deliverDiagnostics() }
    }

    /// Another executor in place of the one that ended: the view keeps its picture until the new one's frame is
    /// whole, waited for as the first one's. Whoever waits for that goes on waiting.
    private func replaceExecutor(on bridge: FilamentBridge) throws {
        // A step on a queue holds the executor that goes: it packs before the new channel opens, and lands later.
        inFlight?.wait()
        executorSettle?.step?.wait()
        if let step = executorRest?.step {
            step.wait()
            hearStep(step)
        }
        let owesTick = executorSettle?.owesTick ?? executorRest?.owesTick ?? false
        executorRest = nil
        executorShow = ExecutorShow(replaced: true, wholeBefore: executorShow.whole)
        bridge.closeFrameExecutor()
        try openExecutor(into: bridge)
        // Before the attach the scene has no view yet: the attach begins the wait.
        guard bridge === self.bridge else { return }
        firstShowStall.newShow()
        let settle = executorSettle ?? ExecutorSettle()
        settle.phase = .waiting
        settle.owesTick = owesTick
        settle.told = false
        settle.answers = 0
        settle.nextStepAt = 0
        executorSettle = settle
        bridge.setFrameExecutorPaused(true)
        continueSettleLater()
    }

    /// The show's executors ended, the last one before its frame was whole: the view keeps the frame of the one
    /// before it.
    var keepsLastPicture: Bool {
        executorShow.ended && executorShow.wholeBefore && !executorShow.whole
    }

    /// What the core made of the executor's failures in a tick's packing (`TrideScene.frameProblems`, read
    /// where the tick ran: the core tells each once): its subject, code and words, forwarded as they are.
    func noteProblems(_ problems: [TrideFrameProblem]) {
        for problem in problems {
            let code = problem.code.isEmpty ? nil : problem.code
            if problem.pointer == "partialDraw" {
                notePartialDraw(problem.message, code: code)
            } else {
                note(TrideKitDiagnostic(
                    kind: .runtime, subject: problem.pointer, message: problem.message, code: code))
            }
        }
    }

    /// The executor's word on the rest of a full frame after an `apply` (R7). `stalled`: the app is
    /// told once a show (`FirstShowStall`) and the steps of a second begin (the wait for the first frame ends on it,
    /// `continueExecutorSettle`). The frame whole, or the executor ended: they end.
    private func followRest(on bridge: FilamentBridge) {
        // While a tick is owed the rest cannot come: the tick's own problem says why, not the executor's 10 s.
        let stalled = frameApplied.stalled.boolValue && executorRest?.owesTick != true
        if firstShowStall.tells(stalled: stalled, ready: frameApplied.ready.boolValue) {
            note(TrideKitDiagnostic(
                kind: .runtime, subject: "frameExecutor", message: Self.firstFrameStalledMessage,
                code: Self.firstFrameStalledCode), again: true)
        }
        if let rest = executorRest {
            let ended = Self.executorEnded(frameApplied.status)
            if rest.step == nil, ended || (frameApplied.ready.boolValue && !rest.owesTick) {
                executorRest = nil
                if packDue { queueStandingPack() }
            } else if rest.waitsForResources, frameApplied.pending == 0 {
                rest.waitsForResources = false
                rest.due = CACurrentMediaTime()
            }
            return
        }
        guard frameApplied.stalled.boolValue, !frameApplied.ready.boolValue else { return }
        let rest = ExecutorRest(due: CACurrentMediaTime() + Self.restStepSeconds)
        rest.owesTick = executorSettle?.owesTick ?? false
        executorRest = rest
        bridge.pumpFrameExecutor(in: Self.restStepSeconds)
    }

    /// A step that was to pack the standing scene's frame failed, and no other is coming: a step now, then
    /// one a second until the frame is whole. A step is a pack; `owesTick`, the core has said that it
    /// packs nothing before a tick (`landRest`, `applyStanding`): a zero-time tick, until one succeeds.
    private func stepForRest(on bridge: FilamentBridge, owesTick: Bool) {
        guard bridge === executorView, !Self.executorEnded(frameApplied.status) else { return }
        let rest = executorRest ?? ExecutorRest(due: CACurrentMediaTime())
        rest.owesTick = owesTick
        executorRest = rest
        bridge.pumpFrameExecutor(in: 0)
    }

    /// A full frame's late rest (R7), called by the pump, which the bridge holds while the app is in
    /// the background: while the scene stands, a step on the build queue once a second,
    /// applied here in a share; a step that brought a portion is followed by the next at once. A
    /// playing scene's own ticks pack the rest, and `pause()` pumps again.
    func continueExecutorRest(on bridge: FilamentBridge) {
        guard let rest = executorRest else { return }
        if let step = rest.step {
            // Its end pumps.
            guard step.isDone else { return }
            landRest(rest, step, on: bridge)
            deliverDiagnostics()
            guard executorRest === rest else { return }
        }
        guard !isPlaying else { return }
        // The wait for a first frame steps itself.
        let wait = executorSettle != nil ? Self.restStepSeconds : rest.due - CACurrentMediaTime()
        guard wait <= 0 else {
            bridge.pumpFrameExecutor(in: wait)
            return
        }
        rest.due = CACurrentMediaTime() + Self.restStepSeconds
        let step = queueSettleStep(ticks: rest.owesTick)
        rest.step = step
        step.whenDone { [weak self, weak bridge] in
            MainActor.assumeIsolated {
                if let bridge, !bridge.isDisposed {
                    bridge.pumpFrameExecutor(in: 0)
                } else {
                    // The view went, and its pump with it: nothing else comes back for the step.
                    self?.landRestStep()
                    self?.deliverDiagnostics()
                }
            }
        }
    }

    /// A finished step of the rest on the bridge. A portion came (the executor counts its 10 s anew):
    /// the next step is due at once, or when its resources are in; none came: a second after this one
    /// was queued.
    private func landRest(_ rest: ExecutorRest, _ step: PreparedFrame, on bridge: FilamentBridge) {
        rest.step = nil
        guard applySettleStep(step, on: bridge) else {
            // The core packs nothing before a tick: that tick now, and again a second after one that fails.
            if step.standing, step.failure == nil {
                rest.owesTick = true
                rest.due = CACurrentMediaTime()
            }
            return
        }
        guard frameApplied.packet != 0, !frameApplied.stalled.boolValue else { return }
        if frameApplied.pending > 0 { rest.waitsForResources = true } else { rest.due = CACurrentMediaTime() }
    }

    /// The rest's step still on the queue, waited for and applied: before a call that ticks or reads
    /// the core on this thread, as `landSettleStep`.
    func landRestStep() {
        guard let rest = executorRest, let step = rest.step else { return }
        step.wait()
        guard let bridge, !bridge.isDisposed else {
            rest.step = nil
            hearStep(step)
            return
        }
        landRest(rest, step, on: bridge)
    }

    /// Whether the rest of a full frame the executor stopped waiting for is still to come (tests).
    @_spi(TrideTesting) public var awaitsFrameRest: Bool { executorRest != nil }

    /// After `handOutWholeFrame`: the first full frame is waited for in shares of the main thread
    /// while the view draws nothing new (R7). The attach returns at once.
    func beginExecutorSettle() {
        executorSettle = nil
        guard bridge != nil, frameExecutor != nil else { return }
        let settle = ExecutorSettle()
        executorSettle = settle
        // No tick comes before the frame is whole, playing or not: the executor says what the core has to hear.
        bridge?.setFrameExecutorPaused(true)
        // A step's end comes back to the wait; without one a turn of its own does.
        if frameRestDue { queueStep(of: settle) } else { continueSettleLater() }
    }

    /// One share of the wait, each bounded: a step the queue finished is applied, and while
    /// no resource is pending the next one is queued; a pending resource is the pump's, which comes
    /// back here. `queueing: false` applies a finished step only (a synchronous call follows, which
    /// must find no step on the queue); the wait goes on in a later turn.
    func continueExecutorSettle(queueing: Bool = true) {
        guard let settle = executorSettle else { return }
        // Its end comes back here, whatever becomes of the view meanwhile.
        if let step = settle.step, !step.isDone { return }
        guard let bridge, !bridge.isDisposed, frameExecutor != nil else {
            if let step = settle.step {
                settle.step = nil
                hearStep(step)
            }
            finishExecutorSettle(settle)
            return
        }
        if settle.phase == .closed {
            finishExecutorSettle(settle)
            return
        }
        if let step = settle.step {
            settle.step = nil
            let closing = settle.phase == .closing, before = frameExecutor
            let packed = applySettleStep(step, on: bridge)
            // Another executor since: its frame is waited for from the start.
            guard frameExecutor === before else {
                continueSettleLater()
                return
            }
            guard !executorHeld else { return }
            if closing {
                // A stand-in refused in its turn, or still on its way: the frame is not the one to show yet.
                if packed, settle.answers < Self.mostAnswers, !Self.executorEnded(frameApplied.status),
                   settle.told || (!frameApplied.ready.boolValue && !frameApplied.stalled.boolValue) {
                    settle.phase = .waiting
                } else {
                    // It failed: a problem of its own, and the frame is whole all the same unless the step
                    // before it failed too.
                    if !frameApplied.ready.boolValue { stepForRest(on: bridge, owesTick: false) }
                    closeExecutorSettle(settle)
                    return
                }
            }
            // A step that failed ends the wait at once, its problem its own: the executor's
            // 10 s are for a rest the core does not pack (R7). One that brought no packet does not
            // end it; the next one waits a display frame.
            guard packed else {
                endExecutorSettle(settle, stepFailed: true, queueing: queueing)
                return
            }
            if !settle.carried {
                let now = CACurrentMediaTime()
                settle.nextStepAt = now + max(frameShare.untilNextFrame(at: now), Self.settlePollSeconds)
            }
        }
        // The app is in the background: the pump comes back here with the foreground.
        guard !executorHeld else { return }
        if settle.phase == .closing {
            queueClosingStep(of: settle, queueing: queueing)
            return
        }
        if frameApplied.ready.boolValue || Self.executorEnded(frameApplied.status) || frameApplied.stalled.boolValue {
            endExecutorSettle(settle, queueing: queueing)
            return
        }
        // A resource pending: an answer on its way pumps at its arrival (R6) and comes back here; with
        // none on its way the executor waits for its uploads (their leases, the budget of pictures):
        // it is looked at again in a share of a frame, not at the pump's 100 ms.
        if frameApplied.pending > 0 && !frameRestDue {
            // Answers the last share had no room for: the pump is due at the next frame.
            if !settle.polling && !frameApplied.more.boolValue && !bridge.frameExecutorAnswerOnItsWay {
                settle.polling = true
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.settlePollSeconds) { [weak self, weak settle] in
                    MainActor.assumeIsolated {
                        self?.whenShareAllows {
                            guard let self, let settle, self.executorSettle === settle else { return }
                            settle.polling = false
                            if settle.step == nil, let bridge = self.bridge, !bridge.isDisposed { self.applyExecutor(on: bridge) }
                            self.continueExecutorSettle()
                        }
                    }
                }
            }
            return
        }
        guard queueing else {
            continueSettleLater()
            return
        }
        let wait = settle.nextStepAt - CACurrentMediaTime()
        guard wait <= 0 else {
            if !settle.polling {
                settle.polling = true
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self, weak settle] in
                    MainActor.assumeIsolated {
                        self?.whenShareAllows {
                            guard let self, let settle, self.executorSettle === settle else { return }
                            settle.polling = false
                            self.continueExecutorSettle()
                        }
                    }
                }
            }
            return
        }
        queueStep(of: settle)
    }

    /// A step of the wait on the build queue; its end comes back to `continueExecutorSettle`.
    private func queueStep(of settle: ExecutorSettle) {
        settle.carried = false
        settle.told = false
        if settle.phase == .closing { settle.answers += 1 }
        let step = queueSettleStep(ticks: settle.owesTick)
        settle.step = step
        step.whenDone { [weak self] in
            MainActor.assumeIsolated { self?.whenShareAllows { self?.continueExecutorSettle() } }
        }
    }

    /// The wait goes on in a later turn of the main thread.
    private func continueSettleLater() {
        DispatchQueue.main.async { [weak self] in self?.whenShareAllows { self?.continueExecutorSettle() } }
    }

    /// Before a step of the app's own (`tickOnce`, `advance`, `reset`; the wait's step on the queue has landed,
    /// `settleFrame`): a first frame that is whole ends its wait here, and the app's step packs what the load
    /// could not draw. One that is not goes on waiting in later turns, the app's step behind what it waits for:
    /// the call does not hold the main thread for answers and uploads (up to 10 s).
    /// Nor does one whose executor told the core something no step has packed yet: the stand-in is in the app's
    /// step, its own bytes may still be on their way.
    func endFirstFrameIfWhole() {
        guard let settle = executorSettle, settle.phase != .waiting, settle.step == nil else { return }
        if settle.phase == .closing, settle.told, settle.answers < Self.mostAnswers { return }
        finishExecutorSettle(settle)
    }

    /// The first full frame waited for here, the main thread held: checks only, no call of the app's. A step on
    /// the queue is waited for, an answer on its way slept for. Nothing when it is whole already or no view
    /// shows the scene.
    @_spi(TrideTesting) public func waitForWholeFrame() {
        TrideKitThreadRule.requireMain()
        guard executorSettle != nil else { return }
        inShare(unlimited: true) {
            while let settle = executorSettle {
                if let step = settle.step {
                    step.wait()
                } else if settle.phase == .waiting, let bridge, !bridge.isDisposed, frameApplied.pending > 0, !frameRestDue {
                    // With no answer on its way the executor waits for its uploads to reach the GPU, which
                    // wakes nothing here: a short sleep, not an `apply` spun idle.
                    bridge.awaitFrameExecutorAnswer(milliseconds: bridge.frameExecutorAnswerOnItsWay
                        ? Self.settleAnswerMilliseconds : Self.settleUploadMilliseconds)
                    applyExecutor(on: bridge)
                } else {
                    // The last step brought no packet: the next one no sooner than a display frame on.
                    let wait = settle.nextStepAt - CACurrentMediaTime()
                    if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                }
                continueExecutorSettle()
                // Nothing comes in the background.
                guard !executorHeld else { return }
            }
        }
    }

    /// A step still on the queue, waited for and applied: before a call that ticks or reads the core
    /// on this thread (`settleFrame`), so no packet of the wait comes after it.
    func landSettleStep() {
        landRestStep()
        guard let step = executorSettle?.step else { return }
        step.wait()
        continueExecutorSettle(queueing: false)
    }

    /// Whether the view still waits for the executor's first full frame (it draws nothing new meanwhile).
    @_spi(TrideTesting) public var awaitsWholeFrame: Bool { executorSettle != nil }

    /// Whether that wait is at its last step: the frame is whole, its problems are being packed (tests).
    @_spi(TrideTesting) public var closesFirstFrame: Bool { executorSettle.map { $0.phase != .waiting } ?? false }

    /// `body` once the first full frame is in (or the wait ended without it): at once when nothing is
    /// awaited.
    @_spi(TrideTesting) public func whenFrameWhole(_ body: @escaping @MainActor () -> Void) {
        guard let settle = executorSettle else {
            body()
            return
        }
        settle.onWhole.append(body)
    }

    /// The frame is whole, stalled, or it will not come. What the executor told the core is answered in a packing,
    /// stand-ins for what it refused among it, and what the load could not draw is told there: the frame shows
    /// after that step, a few when an answer is refused too (`mostAnswers`). A standing scene has no other packing
    /// coming and takes one step at least (R8). A stalled frame's rest is stepped by the pump from here on
    /// (`continueExecutorRest`).
    private func endExecutorSettle(_ settle: ExecutorSettle, stepFailed: Bool = false, queueing: Bool) {
        // A frame whose rest does not come has its own problem (`followRest`); a failed tick's is said.
        if !frameApplied.ready.boolValue, !frameApplied.stalled.boolValue, !executorShow.ended {
            note(TrideKitDiagnostic(
                kind: .runtime, subject: "frameExecutor",
                message: stepFailed
                    ? "the first frame is not whole: a step of it failed (its own problem says why)"
                    : "the first frame is not whole: the executor stopped (status \(frameApplied.status))"))
        }
        let owesAnswer = settle.told && frameApplied.ready.boolValue && settle.answers < Self.mostAnswers
        guard !frameApplied.stalled.boolValue, owesAnswer || (!isPlaying && settle.answers == 0) else {
            // Its next tick packs, unless the scene is paused before it.
            if stepFailed, let bridge { stepForRest(on: bridge, owesTick: false) }
            if settle.answers > 0 { closeExecutorSettle(settle) } else { finishExecutorSettle(settle) }
            return
        }
        settle.phase = .closing
        queueClosingStep(of: settle, queueing: queueing)
    }

    private func queueClosingStep(of settle: ExecutorSettle, queueing: Bool) {
        if queueing { queueStep(of: settle) } else { continueSettleLater() }
    }

    /// The last step is applied. The app hears its problems in the next turn, not in the one that
    /// carried a packet out.
    private func closeExecutorSettle(_ settle: ExecutorSettle) {
        settle.phase = .closed
        DispatchQueue.main.async { [weak self, weak settle] in
            guard let self, let settle, self.executorSettle === settle else { return }
            self.inShare { self.finishExecutorSettle(settle) }
        }
    }

    private func finishExecutorSettle(_ settle: ExecutorSettle) {
        guard executorSettle === settle else { return }
        executorSettle = nil
        if frameApplied.ready.boolValue { executorShow.whole = true }
        bridge?.setFrameExecutorPaused(!isPlaying)
        if resumeDue { tellResumed() }
        // A playing scene's come with its next tick; a standing one whose view went has none coming.
        if settle.phase == .closed || frameApplied.stalled.boolValue || !isPlaying { deliverDiagnostics() }
        bridge?.setNeedsRender()
        // The last step may have packed before what came meanwhile.
        if packDue { queueStandingPack() }
        for body in settle.onWhole { body() }
    }

    /// A status after which the executor shows no whole frame (`tride_exec.h`): misuse or closed, its
    /// stream refused for good, its engine lost.
    nonisolated static func executorEnded(_ status: Int) -> Bool {
        status == 3 || status == 5 || status == 6
    }

    /// The app's picture under the revision `setImage` just returned, handed to the executor in the
    /// same turn of the main thread; nothing before a view built the scene.
    func supplyPhotoToExecutor(name: String, revision: UInt64, picture: HostPicture) {
        guard frameExecutor != nil, let bridge else { return }
        bridge.supplyFrameExecutorPhoto(
            name: name, revision: revision, width: UInt32(picture.width), height: UInt32(picture.height),
            rgba: picture.pixels)
    }

    /// The executor's counters, by name (`FilamentBridge.frameExecutorCounts`); empty without a view.
    @_spi(TrideTesting) public func frameExecutorCounts() -> [String: Int] {
        guard frameExecutor != nil, let bridge else { return [:] }
        return bridge.frameExecutorCounts().mapValues(\.intValue)
    }

    /// Whether a view built the scene.
    @_spi(TrideTesting) public var drawsThroughFrameExecutor: Bool { frameExecutor != nil }
}

#endif
