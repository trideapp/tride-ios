/// The scene lowers its load when the device heats up or loses frames — a ready policy the app turns on with one
/// line: `scene.adaptation = .balanced`. Off by default: then nothing here runs.
///
/// ## Public API
/// - `TrideKitAdaptation` — `.off`, `.balanced` (frame rate first, then sharpness, cloners, effects), `.sharp`
///   (sharpness last: text, fine detail), `.smooth` (frame rate last: scenes under a finger).
/// - `TrideKitScene.adaptation`, `adaptationLevel` (the app's own level; `nil` = the policy's), `minFPS`,
///   `minPixelScale` (the floors; the view's `preferredFPS` and `pixelScale` are the ceilings).
/// - `TrideKitScene.subscribeAdaptationChanges(_:)` → `TrideKitAdaptationChange` on every level change;
///   `TrideFrameStats` carries the level, its reason and the bottleneck.
///
/// ## Non-obvious constraints
/// - The level is the core's (`TrideScene.adapt`, one function for every host): TrideKit only feeds it the heat
///   (`ProcessInfo.thermalState`, at once on its change) and the view's frame counters, about once a second of
///   the tick loop's time, and applies what it returns — the rate (a divisor of 60) to the view's draw loop and
///   the scene's wakes, the pixel scale to the view's drawable; the core takes the cloners' share itself.
/// - A decision is the one the tick that took the feed made: applied with that tick's frame. Never above the
///   view's `preferredFPS` (60 when unset) and `pixelScale` (the screen's when unset).
/// - The default floor of the pixel scale is half the screen's, never below 1 (`adaptationPixelScaleFloor`).
/// - The view that shows the scene applies it (`AdaptationViewHost`, the views' coordinator); a scene in no
///   view is fed no counters, only the heat.

#if canImport(TrideKitFilamentBridge)

import Foundation
import TrideKitFilamentBridge

/// Whether and how a scene lowers its load (`TrideKitScene.adaptation`).
public enum TrideKitAdaptation: String, Sendable, Equatable, CaseIterable {
    /// Today's behaviour: nothing is lowered (the default).
    case off
    /// 60 → 30 frames a second first, then sharpness (pixel scale), then the costliest cloners, then effects.
    case balanced
    /// Sharpness last: frame rate, cloners, effects, sharpness — text and fine detail stay crisp.
    case sharp
    /// Frame rate last: sharpness, cloners, effects, frame rate — a scene under a finger stays responsive.
    case smooth
}

/// A change of the adaptive-load level (`TrideKitScene.subscribeAdaptationChanges`), for the app's analytics.
public struct TrideKitAdaptationChange: Sendable, Equatable {
    /// The level now and before (0 = nothing lowered).
    public let level: Int
    public let previousLevel: Int
    public let reason: TrideKitAdaptationReason
    public let bottleneck: TrideKitBottleneck
    /// Frames a second the view draws at now, and its pixel scale.
    public let fps: Int
    public let pixelScale: Double
}

/// The view showing a scene: it takes the rate and the pixel scale again when the policy's decision changes.
@MainActor
protocol AdaptationViewHost: AnyObject {
    func adaptationChanged()
}

/// What a scene keeps of the policy between frames (main thread).
@MainActor
final class AdaptationFeed {
    /// Tick-loop time between two feeds.
    static let feedEveryMs: Float = 1000

    var mode: TrideKitAdaptation = .off
    var manualLevel: Int?
    var minFPS: Int?
    var minPixelScale: Double?
    /// The view's ceilings and its screen's scale.
    var maxFPS = 60
    var maxPixelScale: Double = 1
    var screenScale: Double = 1
    /// What the core was last told.
    var sentMode: TrideAdaptation = .off
    var sentLimits: TrideAdaptationLimits?
    /// Tick-loop time since the last feed; the next wake feeds at once (heat changed, a profile turned on).
    var sinceFeedMs: Float = 0
    var feedNow = false
    /// A feed went out since the decision was last read: the next applied frame carries its tick's.
    var fed = false
    /// The decision the view applies now; `nil` = none yet (the view's own rate and scale).
    var decision: TrideAdaptationDecision?
    var handlers: [(id: UInt64, handler: @MainActor (TrideKitAdaptationChange) -> Void)] = []
    weak var view: AdaptationViewHost?
    /// The device's heat now (tests stand in for the OS).
    var readHeat: () -> TrideHeat = { AdaptationFeed.heat(ProcessInfo.processInfo.thermalState) }
    /// `nonisolated(unsafe)` so `deinit` can remove it.
    nonisolated(unsafe) var thermalObserver: NSObjectProtocol?

    var isOn: Bool { sentMode != .off }

    /// The core's mode for the app's `mode` and `manualLevel`: a level is the app's on the mode's order
    /// (balanced's while off).
    var coreMode: TrideAdaptation {
        let profile: TrideAdaptationProfile? = switch mode {
        case .off: nil
        case .balanced: .balanced
        case .sharp: .sharp
        case .smooth: .smooth
        }
        if let manualLevel {
            return .manual(profile: profile ?? .balanced, level: UInt8(clamping: max(0, manualLevel)))
        }
        return profile.map { .profile(profile: $0) } ?? .off
    }

    var limits: TrideAdaptationLimits {
        let floor = minPixelScale ?? Double(adaptationPixelScaleFloor(screenScale: Float(screenScale)))
        return TrideAdaptationLimits(
            maxFps: UInt32(clamping: max(1, maxFPS)),
            minFps: UInt32(clamping: max(0, minFPS ?? 0)),
            maxPixelScale: Float(maxPixelScale),
            minPixelScale: Float(floor))
    }

    deinit {
        if let thermalObserver { NotificationCenter.default.removeObserver(thermalObserver) }
    }

    static func heat(_ state: ProcessInfo.ThermalState) -> TrideHeat {
        switch state {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        @unknown default: .unknown
        }
    }

    static func reason(_ r: TrideAdaptationReason) -> TrideKitAdaptationReason {
        switch r {
        case .none: .none
        case .heat: .heat
        case .cpu: .cpu
        case .gpu: .gpu
        case .losses: .losses
        case .manual: .manual
        }
    }

    static func bottleneck(_ b: TrideBottleneck) -> TrideKitBottleneck {
        switch b {
        case .unseen: .unseen
        case .cpu: .cpu
        case .gpu: .gpu
        }
    }
}

@available(iOS 17.0, macCatalyst 17.0, *)
extension TrideKitScene {
    /// Whether and how the scene lowers its load when the device heats up or loses frames: `.off` (the default,
    /// today's behaviour), `.balanced`, `.sharp` or `.smooth` — the order the steps come in. TrideKit feeds the
    /// heat and the view's frame losses to the runtime's policy and applies its level: the view's frame rate
    /// (never above its `preferredFPS`), its pixel scale (never above its `pixelScale`), the scene's costliest
    /// cloners and its noise and Curl detail. Main thread.
    public var adaptation: TrideKitAdaptation {
        get { adaptationFeed.mode }
        set {
            TrideKitThreadRule.requireMain()
            adaptationFeed.mode = newValue
            sendAdaptationMode()
        }
    }

    /// The app's own level (0 … 4) on the order `adaptation` names (`.balanced`'s while it is off): for debugging
    /// and apps that decide themselves. `nil` (the default) leaves the level to the policy. Main thread.
    public var adaptationLevel: Int? {
        get { adaptationFeed.manualLevel }
        set {
            TrideKitThreadRule.requireMain()
            adaptationFeed.manualLevel = newValue.map { max(0, $0) }
            sendAdaptationMode()
        }
    }

    /// The lowest frame rate the policy goes to; `nil` = no floor (it stops at 30). A floor above the view's
    /// `preferredFPS` is that rate. Main thread.
    public var minFPS: Int? {
        get { adaptationFeed.minFPS }
        set {
            TrideKitThreadRule.requireMain()
            adaptationFeed.minFPS = newValue
            sendAdaptationLimits()
        }
    }

    /// The lowest pixel scale the policy goes to; `nil` = half the screen's, never below 1 (1.5 on a 3x screen,
    /// 1 on a 2x one). A floor above the view's `pixelScale` is that scale. Main thread.
    public var minPixelScale: Double? {
        get { adaptationFeed.minPixelScale }
        set {
            TrideKitThreadRule.requireMain()
            adaptationFeed.minPixelScale = newValue
            sendAdaptationLimits()
        }
    }

    /// Receive every change of the adaptive-load level — on the main actor, with the frame that applies it.
    /// Turning adaptation off from a level above 0 is a change to 0.
    @discardableResult
    public func subscribeAdaptationChanges(
        _ handler: @escaping @MainActor (TrideKitAdaptationChange) -> Void
    ) -> TrideKitSubscription {
        TrideKitThreadRule.requireMain()
        let token = makeSubscription()
        adaptationFeed.handlers.append((token.id, handler))
        return token
    }

    // MARK: - The view's side

    /// The view showing the scene, which applies the rate and the pixel scale.
    var adaptationView: AdaptationViewHost? {
        get { adaptationFeed.view }
        set { adaptationFeed.view = newValue }
    }

    /// The view's own rate (`preferredFPS`, else 60): the policy's ceiling.
    func setAdaptationRateCeiling(_ fps: Int) {
        guard adaptationFeed.maxFPS != fps else { return }
        adaptationFeed.maxFPS = fps
        sendAdaptationLimits()
    }

    /// The view's own pixel scale (`pixelScale`, else the screen's) and the screen's scale.
    func setAdaptationScaleCeiling(_ scale: Double, screenScale: Double) {
        guard adaptationFeed.maxPixelScale != scale || adaptationFeed.screenScale != screenScale else { return }
        adaptationFeed.maxPixelScale = scale
        adaptationFeed.screenScale = screenScale
        sendAdaptationLimits()
    }

    /// The rate the view draws and wakes the scene at; `nil` = the view's own (adaptation off, no decision yet).
    var adaptedFPS: Int? {
        guard adaptationFeed.isOn, let d = adaptationFeed.decision else { return nil }
        return min(Int(d.fps), adaptationFeed.maxFPS)
    }

    /// The pixel scale the view draws at; `nil` = the view's own.
    var adaptedPixelScale: Double? {
        guard adaptationFeed.isOn, let d = adaptationFeed.decision else { return nil }
        return min(Double(d.pixelScale), adaptationFeed.maxPixelScale)
    }

    // MARK: - The feed

    /// Before a wake's tick: about once a second of the loop's time (or at once after a change of heat), the
    /// heat and the view's counters go to the runtime with the tick's inputs.
    func feedAdaptation(dtMs: Float) {
        let feed = adaptationFeed
        guard feed.isOn else { return }
        feed.sinceFeedMs += dtMs
        guard feed.feedNow || feed.sinceFeedMs >= AdaptationFeed.feedEveryMs else { return }
        feed.feedNow = false
        feed.sinceFeedMs = 0
        sendAdaptationLimits()
        var counts = TrideFrameCounts(stepsLate: 0, vsyncsMissed: 0, framesDroppedByGpu: 0)
        if let bridge = attachedBridge {
            let c = bridge.frameCounts
            counts = TrideFrameCounts(
                stepsLate: UInt64(max(0, c.stepsLate)),
                vsyncsMissed: UInt64(max(0, c.vsyncsMissed)),
                framesDroppedByGpu: UInt64(max(0, c.framesDroppedByGpu)))
        }
        do {
            try trideScene.adapt(heat: feed.readHeat(), counts: counts)
            feed.fed = true
        } catch {
            note(TrideKitDiagnostic(kind: .runtime, subject: "adaptation", message: error.localizedDescription))
        }
    }

    /// After a frame was applied: the decision of the tick that took the last feed.
    func adaptationFrameApplied() {
        guard adaptationFeed.fed else { return }
        adaptationFeed.fed = false
        takeAdaptationDecision()
    }

    /// The app's mode to the core: off and a manual level decide at once, a profile with the next wake's feed.
    private func sendAdaptationMode() {
        let feed = adaptationFeed
        let mode = feed.coreMode
        guard mode != feed.sentMode else { return }
        if feed.sentMode == .off { feed.sentLimits = nil }
        feed.sentMode = mode
        // The limits first: the mode lands after them (`set_adaptation` lands the waiting inputs).
        sendAdaptationLimits()
        do {
            try trideScene.setAdaptation(adaptation: mode)
        } catch {
            note(TrideKitDiagnostic(kind: .runtime, subject: "adaptation", message: error.localizedDescription))
        }
        observeHeat(feed.isOn)
        feed.feedNow = feed.isOn
        takeAdaptationDecision()
    }

    /// The ceilings and floors to the core when they changed and adaptation is on (a tick's input).
    private func sendAdaptationLimits() {
        let feed = adaptationFeed
        guard feed.isOn else { return }
        let limits = feed.limits
        guard limits != feed.sentLimits else { return }
        do {
            try trideScene.setAdaptationLimits(limits: limits)
            feed.sentLimits = limits
            // A decision on the new limits comes with the next wake's feed.
            feed.feedNow = true
        } catch {
            note(TrideKitDiagnostic(kind: .runtime, subject: "adaptation", message: error.localizedDescription))
        }
    }

    /// Follow the device's heat while adaptation is on: a change feeds at the next wake.
    private func observeHeat(_ on: Bool) {
        let feed = adaptationFeed
        if !on, let observer = feed.thermalObserver {
            NotificationCenter.default.removeObserver(observer)
            feed.thermalObserver = nil
        } else if on, feed.thermalObserver == nil {
            feed.thermalObserver = NotificationCenter.default.addObserver(
                forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
            ) { [weak feed] _ in
                MainActor.assumeIsolated { feed?.feedNow = true }
            }
        }
    }

    /// The runtime's decision now: a new one reaches the view and, for a new level, the handlers.
    private func takeAdaptationDecision() {
        let feed = adaptationFeed
        let decision = trideScene.adaptationDecision()
        let shown = feed.isOn ? decision : nil
        guard shown != feed.decision else { return }
        let before = Int(feed.decision?.level ?? 0)
        feed.decision = shown
        feed.view?.adaptationChanged()
        if shown?.lighterBloom == true {
            // The effects rung's host half: no cheaper bloom to switch to yet (the core says its own half).
            note(TrideKitDiagnostic(kind: .runtime, subject: "adaptation",
                                    message: "a cheaper bloom is not built yet - the scene's bloom stays as designed"))
        }
        let level = Int(shown?.level ?? 0)
        guard level != before else { return }
        let change = TrideKitAdaptationChange(
            level: level,
            previousLevel: before,
            reason: shown.map { AdaptationFeed.reason($0.reason) } ?? .none,
            bottleneck: shown.map { AdaptationFeed.bottleneck($0.bottleneck) } ?? .unseen,
            fps: shown.map { Int($0.fps) } ?? feed.maxFPS,
            pixelScale: shown.map { Double($0.pixelScale) } ?? feed.maxPixelScale)
        TrideLog.info("TrideKitScene", "adaptation level \(before) → \(level) (\(change.reason.rawValue))")
        for entry in feed.handlers { entry.handler(change) }
    }

    /// The adaptation fields of `frameStats()`.
    var adaptationStats: (level: Int, reason: TrideKitAdaptationReason, bottleneck: TrideKitBottleneck) {
        guard let d = adaptationFeed.decision else { return (0, .none, .unseen) }
        return (Int(d.level), AdaptationFeed.reason(d.reason), AdaptationFeed.bottleneck(d.bottleneck))
    }
}

#endif  // canImport(TrideKitFilamentBridge)
