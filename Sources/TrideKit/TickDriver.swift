/// CADisplayLink-driven frame timer that clamps delta time before forwarding milliseconds into `TrideScene.tick`.
///
/// ## Public API
/// - `TickDriver` — start/stop display link and invoke a closure with stable `dtMs` each wake;
///   `preferredRate` — the host's render rate: the link wakes at most that often; on macOS
///   `displaySource` — the view whose display paces the loop.
/// - `FramePacer` / `TickClock` — the wake rule and the step it hands the core, host-independent
///   (unit-tested on macOS); `FramePacer.lateVsyncs` and `DrawPacer` — the views' draw loops and the
///   late vsyncs the frame statistics count.
///
/// ## Non-obvious constraints
/// - Uses main runloop `.common` mode; caps dt at 33ms (two 60Hz frames) after measuring
///   elapsed time via consecutive `timestamp` values (not `targetTimestamp - timestamp`, which
///   is the nominal frame interval, not wall time between callbacks). With a render rate the cap is
///   two of its frames, so 30 wakes a second still hand the core every millisecond.
/// - A render rate never changes the scene's logic rate: the core steps a fixed 60 Hz over the time a
///   wake hands it.
///   Touches are queued in the core (`pointer`) and resolve on the next wake.
/// - `nil` = every display frame, exactly as before the render rate existed: the link's
///   `preferredFrameRateRange` is left untouched.
/// - macOS 14+: the link is the scene view's (`NSView.displayLink`, which follows the
///   view's display and rests while it shows nowhere), else the main screen's until a view comes;
///   with no screen at all the loop waits for a view and says so once. `FramePacer` gates every wake
///   on both platforms.

import Foundation
import QuartzCore
import os


/// The host's render rate as the views take it: `nil` keeps the default; a value of 0
/// or less is refused (the default stays, the view warns once). A rate above the screen's is the
/// screen's: the system caps the link and `FramePacer` never wakes twice in one display frame.
enum RenderRate {
    static func resolve(_ requested: Int?) -> (fps: Int?, refused: Bool) {
        guard let requested else { return (nil, false) }
        return requested > 0 ? (requested, false) : (nil, true)
    }

    static func refusalMessage(_ requested: Int) -> String {
        "preferredFPS \(requested) is not a frame rate (it must be above 0) — the view keeps its default rate"
    }

    /// What Filament hears of the pace (`FilamentBridge.setFrameRate`), so its dynamic resolution
    /// aims at the frame time the view really has: the display's refresh rate and
    /// `interval = round(refreshRate / drawRate)`, at least 1. `drawRate` is what the view draws
    /// (`preferredFPS`, else 60), so no rate keeps today's 16.7 ms target on 60 and 120 Hz screens.
    /// The display rate is the screen's maximum (0 or less = 60); an iPhone without
    /// `CADisableMinimumFrameDurationOnPhone` is held at 60 by the system, so 60 there.
    static func filamentPace(drawRate: Int, screenMaximum: Int, phoneHeldAt60: Bool) -> (refreshRate: Double, interval: Int) {
        var refresh = screenMaximum > 0 ? screenMaximum : 60
        if phoneHeldAt60 { refresh = min(refresh, 60) }
        let draws = max(1, drawRate)
        let interval = Int((Double(refresh) / Double(draws)).rounded())
        return (Double(refresh), min(255, max(1, interval)))
    }
}

/// Which display callbacks wake the scene at a render rate: a wake is due once the time
/// since the last one reaches the rate's interval, less half a display frame — so 30 on a 60 Hz or
/// a 120 Hz screen wakes every second or fourth callback, steadily, through vsync jitter. The leftover
/// is kept (a rate that does not divide the screen's averages out) within half an interval: a stall
/// is not caught up with a burst of wakes.
///
/// `lateVsyncs` after a wake: the vsync periods it came after the vsync the rate would have woken on
/// (vsyncs the loop never heard: the main thread was busy); 0 on time, after a reset, and where every
/// vsync of a rate that does not divide the screen's comes in (50 or 45 on 60 Hz). The period is
/// `setDisplayRate`'s (60 Hz until set). The rule the frame statistics count by, shared with the
/// Android bridge through one vector table.
struct FramePacer {
    /// Wakes a second; `nil` = every callback.
    private(set) var fps: Int?
    private var lastCallback: CFTimeInterval?
    private var budget: CFTimeInterval = 0
    /// One vsync period, seconds; 60 Hz until `setDisplayRate`.
    private var period: CFTimeInterval = 1.0 / 60.0
    /// Vsync periods the last admitted wake came late by (0 when on time or not admitted).
    private(set) var lateVsyncs = 0

    init(fps: Int? = nil) {
        self.fps = fps
    }

    /// Seconds between wakes; `nil` = every callback.
    var interval: CFTimeInterval? { fps.map { 1.0 / CFTimeInterval($0) } }

    mutating func setRate(_ fps: Int?) {
        self.fps = fps
        budget = 0
    }

    mutating func reset() {
        lastCallback = nil
        budget = 0
    }

    /// The vsync rate `lateVsyncs` counts in (0 or less = 60).
    mutating func setDisplayRate(_ hz: Double) {
        period = 1.0 / (hz > 0 ? hz : 60.0)
    }

    /// `true` when the callback at `now` (seconds) wakes the scene.
    mutating func admit(_ now: CFTimeInterval) -> Bool {
        lateVsyncs = 0
        guard let interval else {
            // Without a rate every vsync is due: each one the loop did not hear is a period late.
            if let last = lastCallback { lateVsyncs = max(0, vsyncs(in: now - last) - 1) }
            lastCallback = now
            return true
        }
        guard let last = lastCallback else {
            lastCallback = now
            budget = 0
            return true
        }
        let frame = now - last
        guard frame > 0 else { return false }
        lastCallback = now
        let late = lateWithin(frame, interval)
        budget += frame
        if budget < interval - frame / 2 { return false }
        budget = min(max(budget - interval, -interval / 2), interval / 2)
        lateVsyncs = late
        return true
    }

    /// Vsync periods in `seconds`, whole (jitter rounds away).
    private func vsyncs(in seconds: CFTimeInterval) -> Int {
        Int((seconds / period).rounded())
    }

    /// The vsyncs since the last callback span `frame`; those the loop did not hear are the first
    /// `n − 1`. The rate would have woken on the first of them where the budget reaches its
    /// threshold, as `admit` takes a single period; the wake now came the rest of the periods after it.
    private func lateWithin(_ frame: CFTimeInterval, _ interval: CFTimeInterval) -> Int {
        let n = vsyncs(in: frame)
        if n <= 1 { return 0 }
        let need = interval - period / 2 - budget
        let due = need <= 0 ? 1 : max(1, Int((need / period).rounded(.up)))
        return due < n ? n - due : 0
    }
}

/// A view's draw loop over its own display link, which calls only at the link's rate (30 on a 60 Hz
/// screen calls every other vsync): `FramePacer` gates the calls to the draw rate with the link's
/// period (`targetTimestamp − timestamp`) as its vsync, so the vsyncs the link skips on purpose are
/// never late, and its late count is turned into the display's periods (`displayHz`). A change of
/// the link's period starts the pacer afresh: the gap across the change is not lateness.
struct DrawPacer {
    private var pacer: FramePacer
    private var linkPeriod: CFTimeInterval = 0
    /// Display periods the last admitted call came late by.
    private(set) var lateVsyncs = 0

    init(fps: Int?) {
        pacer = FramePacer(fps: fps)
    }

    mutating func setRate(_ fps: Int?) {
        pacer.setRate(fps)
    }

    mutating func reset() {
        pacer.reset()
        lateVsyncs = 0
    }

    /// `true` when the link's call at `timestamp` draws; `linkPeriod` = the link's
    /// `targetTimestamp − timestamp`, `displayHz` = the display's refresh rate.
    mutating func admit(_ timestamp: CFTimeInterval, linkPeriod: CFTimeInterval, displayHz: Double) -> Bool {
        if linkPeriod > 0, abs(linkPeriod - self.linkPeriod) > linkPeriod * 0.05 {
            self.linkPeriod = linkPeriod
            pacer.setDisplayRate(1.0 / linkPeriod)
            pacer.reset()
        }
        let admitted = pacer.admit(timestamp)
        let displayPeriods = self.linkPeriod > 0 ? max(1, Int((self.linkPeriod * (displayHz > 0 ? displayHz : 60)).rounded())) : 1
        lateVsyncs = pacer.lateVsyncs * displayPeriods
        return admitted
    }
}

/// The step a wake hands the core: wall time since the previous wake, capped at two frames of the
/// wake rate (two 60 Hz frames without one) so a stall is not one giant step. One tick per wake: the
/// core owns its 60 Hz steps.
struct TickClock {
    static let maxFrameMs: Float = 33.0

    var pacer = FramePacer()
    private var prevWake: CFTimeInterval?

    var maxStepMs: Float {
        guard let interval = pacer.interval else { return Self.maxFrameMs }
        return max(Self.maxFrameMs, Float(interval * 2000.0))
    }

    mutating func reset() {
        pacer.reset()
        prevWake = nil
    }

    /// The step in ms for a display callback at `now`, or `nil` when the callback does not wake the
    /// scene; `nominal` (the link's frame duration) stands in for the first wake's elapsed time.
    mutating func wake(at now: CFTimeInterval, nominal: CFTimeInterval) -> Float? {
        guard pacer.admit(now) else { return nil }
        let dt = prevWake.map { max(0, now - $0) } ?? max(0, nominal)
        prevWake = now
        return min(Float(dt * 1000.0), maxStepMs)
    }
}

#if os(iOS) || targetEnvironment(macCatalyst)

@available(iOS 17.0, macCatalyst 17.0, *)
@MainActor
final class TickDriver {

    /// Default per-frame ms cap: two frames at 60Hz (~33ms). Limits catch-up after stalls
    /// without collapsing long gaps into a single 16ms step (which used nominal frame interval).
    static let maxFrameMs: Float = TickClock.maxFrameMs

    private let onTick: (Float) -> Void
    /// `nonisolated(unsafe)` so `deinit` can invalidate it: a scene dropped while playing must not
    /// leave a display link firing for the rest of the process.
    nonisolated(unsafe) private var displayLink: CADisplayLink?
    /// Wake rule + wall-clock dt between wakes (`CADisplayLink.timestamp`, host time).
    private var clock = TickClock()

    /// The render rate the link wakes at; `nil` = every display frame.
    var preferredRate: Int? { clock.pacer.fps }

    /// The longest step one wake hands the core (`TickClock.maxStepMs`).
    var maxStepMs: Float { clock.maxStepMs }

    init(onTick: @escaping (Float) -> Void) {
        self.onTick = onTick
    }

    deinit {
        // The link retains its proxy until invalidated; invalidate it on the run loop it was added to.
        guard let link = displayLink else { return }
        if Thread.isMainThread {
            link.invalidate()
        } else {
            nonisolated(unsafe) let pending = link
            DispatchQueue.main.async { pending.invalidate() }
        }
    }

    func start() {
        guard displayLink == nil else { return }
        let proxy = DisplayLinkProxy { [weak self] link in
            self?.handle(link)
        }
        let link = CADisplayLink(
            target: proxy,
            selector: #selector(DisplayLinkProxy.tick(_:))
        )
        if let fps = clock.pacer.fps { link.preferredFrameRateRange = Self.range(fps) }
        link.add(to: .main, forMode: .common)
        displayLink = link
        TrideLog.debug("TickDriver", "CADisplayLink started")
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        clock.reset()
        TrideLog.debug("TickDriver", "CADisplayLink stopped")
    }

    /// Wake at most `fps` times a second from the next display frame (`nil`: every frame). The step
    /// stays measured from the last wake, so a change mid-run loses no time.
    func setPreferredRate(_ fps: Int?) {
        guard fps != clock.pacer.fps else { return }
        let wasPaced = clock.pacer.fps != nil
        clock.pacer.setRate(fps)
        guard let link = displayLink else { return }
        if let fps {
            link.preferredFrameRateRange = Self.range(fps)
        } else if wasPaced {
            link.preferredFrameRateRange = .default
        }
    }

    private static func range(_ fps: Int) -> CAFrameRateRange {
        let rate = Float(fps)
        return CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
    }

    private func handle(_ link: CADisplayLink) {
        // The first wake has no previous one: the link's frame duration stands in.
        guard let dtMs = clock.wake(at: link.timestamp, nominal: link.targetTimestamp - link.timestamp) else { return }
        onTick(dtMs)
    }

    /// `CADisplayLink` accepts only Objective-C selectors; this proxy
    /// adapts the Swift closure into one. Living separately from
    /// `TickDriver` keeps the driver safely deallocate-able.
    private final class DisplayLinkProxy: NSObject {
        let handler: (CADisplayLink) -> Void
        init(handler: @escaping (CADisplayLink) -> Void) { self.handler = handler }
        @objc func tick(_ link: CADisplayLink) { handler(link) }
    }
}

#elseif os(macOS) && canImport(AppKit)

import AppKit

@MainActor
final class TickDriver {
    static let maxFrameMs: Float = TickClock.maxFrameMs

    private let onTick: (Float) -> Void
    /// `nonisolated(unsafe)` so `deinit` can invalidate it (as on iOS).
    nonisolated(unsafe) private var displayLink: CADisplayLink?
    private var clock = TickClock()
    /// `start()` was called and `stop()` was not.
    private var running = false
    /// A loop with no display to tick from was reported (once per process).
    private static var noDisplayReported = false

    /// The view whose display paces the loop (`NSView.displayLink`); `nil` = the main screen's. A change
    /// while running moves the loop to the new display at once; the step stays measured from the
    /// last wake.
    weak var displaySource: NSView? {
        didSet {
            guard running, oldValue !== displaySource else { return }
            relink()
        }
    }

    var preferredRate: Int? { clock.pacer.fps }

    var maxStepMs: Float { clock.maxStepMs }

    init(onTick: @escaping (Float) -> Void) {
        self.onTick = onTick
    }

    deinit {
        guard let link = displayLink else { return }
        if Thread.isMainThread {
            link.invalidate()
        } else {
            nonisolated(unsafe) let pending = link
            DispatchQueue.main.async { pending.invalidate() }
        }
    }

    func start() {
        guard !running else { return }
        running = true
        relink()
    }

    func stop() {
        running = false
        displayLink?.invalidate()
        displayLink = nil
        clock.reset()
        TrideLog.debug("TickDriver", "display link stopped")
    }

    func setPreferredRate(_ fps: Int?) {
        guard fps != clock.pacer.fps else { return }
        let wasPaced = clock.pacer.fps != nil
        clock.pacer.setRate(fps)
        guard let link = displayLink else { return }
        if let fps {
            link.preferredFrameRateRange = Self.range(fps)
        } else if wasPaced {
            link.preferredFrameRateRange = .default
        }
    }

    /// A link from the view's display, else the main screen's; none without either.
    private func relink() {
        displayLink?.invalidate()
        displayLink = nil
        let proxy = DisplayLinkProxy { [weak self] link in
            self?.handle(link)
        }
        let selector = #selector(DisplayLinkProxy.tick(_:))
        let link: CADisplayLink
        if let view = displaySource, view.window != nil {
            link = view.displayLink(target: proxy, selector: selector)
        } else if let screen = NSScreen.main {
            link = screen.displayLink(target: proxy, selector: selector)
        } else {
            if !Self.noDisplayReported {
                Self.noDisplayReported = true
                TrideLog.warning("TickDriver", "no display to tick from: the scene's loop waits for a view in a window")
            }
            return
        }
        if let fps = clock.pacer.fps { link.preferredFrameRateRange = Self.range(fps) }
        link.add(to: .main, forMode: .common)
        displayLink = link
        TrideLog.debug("TickDriver", "display link started")
    }

    private static func range(_ fps: Int) -> CAFrameRateRange {
        let rate = Float(fps)
        return CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
    }

    private func handle(_ link: CADisplayLink) {
        guard let dtMs = clock.wake(at: link.timestamp, nominal: link.targetTimestamp - link.timestamp) else { return }
        onTick(dtMs)
    }

    private final class DisplayLinkProxy: NSObject {
        let handler: (CADisplayLink) -> Void
        init(handler: @escaping (CADisplayLink) -> Void) { self.handler = handler }
        @objc func tick(_ link: CADisplayLink) { handler(link) }
    }
}

#else

@MainActor
final class TickDriver {
    static let maxFrameMs: Float = TickClock.maxFrameMs

    private let onTick: (Float) -> Void
    private var pacer = FramePacer()

    var preferredRate: Int? { pacer.fps }

    var maxStepMs: Float { TickClock.maxFrameMs }

    init(onTick: @escaping (Float) -> Void) {
        self.onTick = onTick
    }

    func setPreferredRate(_ fps: Int?) {
        pacer.setRate(fps)
    }

    func start() {
        TrideLog.debug("TickDriver", "TickDriver start ignored: no display link on this platform")
    }

    func stop() {
        TrideLog.debug("TickDriver", "TickDriver stop ignored: no display link on this platform")
    }
}

#endif
