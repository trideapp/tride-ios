/// What one display frame gives the frame executor on the main thread: half of it, by the display's
/// rate. Every call that applies the executor (a wake of the scene, its pump, a step of the first
/// frame) takes from the same half, whatever their number in the frame.
///
/// ## Public API (module)
/// - `FrameShare` — `displayFrame(at:refreshRate:)` the display's clock; `left(at:)` seconds left of the
///   share of the frame at a moment; `wait(at:)` how long a call that can wait should; `charge(from:to:)`
///   what a call took; `longestCall` / `longestFrame` — the most one call and one frame's calls took.
/// - `CallTail.took(_:)` / `FrameShare.tail` — what a call takes after its last `apply`, foreseen.
/// - `FrameShare.budget(until:now:)` — the executor's `budgetMicroseconds`.
/// - `MainBook` — a clock of all TrideKit's main-thread work of a display frame, beside the share.
///
/// ## Non-obvious constraints
/// - Frames are counted from the display's last one, in seconds of `CACurrentMediaTime`
///   (`CADisplayLink.timestamp` is in the same clock). Until a display says (a view loads its scene
///   before it is in a window) they are the fastest one's, 120 Hz: a share no display finds too long.
/// - A call that can wait (the pump) begins with at least half of the share left: the executor uploads
///   one resource whole whatever its budget. One that cannot (a wake) goes with what there is.
/// - A call longer than its frame is charged to the frame it ends in with the time it took of that one.
/// - The share is the call's, not its `apply`'s: what follows the last `apply` in a call (the
///   problems, the app's handlers) is foreseen from the calls before, of any scene: the
///   longest of late, a shorter one bringing it down by a quarter of the difference; at most half a share.

import Foundation

/// What a main-thread call takes after its last `apply`, foreseen, seconds.
struct CallTail {
    private(set) var foreseen = 0.0

    mutating func took(_ seconds: Double) {
        foreseen = seconds >= foreseen ? seconds : foreseen - (foreseen - seconds) / 4
    }

    /// The process's scenes share one measure: a new scene has it at once.
    @MainActor static var process = CallTail()
}

struct FrameShare {
    /// The end of a call the app itself waits for: no share bounds it.
    static let noLimit = Double.infinity

    /// Seconds of one display frame.
    private(set) var period = 1.0 / 120.0
    /// A moment a display frame began.
    private var vsync = 0.0
    /// The frame `spent` belongs to, by its beginning.
    private var counted = -Double.infinity
    private var spent = 0.0
    /// The longest call, and the most the calls of one frame took together, seconds (a call the app waits
    /// for too).
    private(set) var longestCall = 0.0
    private(set) var longestFrame = 0.0

    /// Half a display frame, seconds.
    var whole: Double { period / 2 }

    /// The display began a frame at `timestamp`; `refreshRate` a second (0 or less: 60).
    mutating func displayFrame(at timestamp: Double, refreshRate: Double) {
        vsync = timestamp
        period = 1.0 / (refreshRate > 0 ? refreshRate : 60.0)
    }

    /// Seconds left at `now` of the share of its frame, 0 when it is used up.
    func left(at now: Double) -> Double {
        // The display's clock moves the beginnings a little: half a period tells two frames apart.
        guard abs(begin(now) - counted) < period / 2 else { return whole }
        return max(0, whole - spent)
    }

    /// Seconds a call that can wait should: 0 to begin now, else to the next frame.
    func wait(at now: Double) -> Double {
        left(at: now) >= whole / 2 ? 0 : untilNextFrame(at: now)
    }

    func untilNextFrame(at now: Double) -> Double {
        max(0, begin(now) + period - now)
    }

    /// A call ran from `start` to `end`.
    mutating func charge(from start: Double, to end: Double) {
        let frame = begin(end)
        let before = abs(frame - counted) < period / 2 ? spent : 0
        counted = frame
        spent = before + end - max(start, frame)
        longestCall = max(longestCall, end - start)
        longestFrame = max(longestFrame, before + end - start)
    }

    /// What a call is foreseen to take after its last `apply`, seconds: never more than half a share.
    @MainActor var tail: Double { min(CallTail.process.foreseen, whole / 2) }

    /// The executor's budget in a call whose share ends at `end`, µs: what is left at `now`, 0 past it.
    static func budget(until end: Double, now: Double) -> UInt32 {
        let most = Double(Int32.max)
        return UInt32(max(0, min(most, ((end - now) * 1e6).rounded(.down))))
    }

    /// The beginning of the display frame `now` is in.
    func begin(_ now: Double) -> Double {
        vsync + ((now - vsync) / period).rounded(.down) * period
    }
}

/// TrideKit's work on the main thread while the frame executor draws a scene, by display frame: every
/// call that applies the executor, the steps of the first frame, the problems told, the view's draw.
/// `FrameShare` says what a call may take; this says what all of them took, limits nothing. The app's
/// own calls (`play`, a binding) and the system's (layout, the layer's commit) are not in it.
struct MainBook {
    private var counted = -Double.infinity
    private var spent = 0.0
    /// How many calls are open: what a call makes inside another is in the outer one's time.
    private var open = 0
    private var began = 0.0
    /// The most one display frame took, seconds.
    private(set) var longestFrame = 0.0
    /// The longest draw of the view, and the build (`load(into:)`, `attachBridge`) in its turn, seconds.
    private(set) var longestDraw = 0.0
    private(set) var attach = 0.0
    /// The parts of that build and of the view's dress after it (`ExecutorSettle.dress`), by name, seconds.
    private(set) var parts: [String: Double] = [:]

    mutating func begin(at now: Double) {
        if open == 0 { began = now }
        open += 1
    }

    /// The outermost call ended at `now`, in the display frame that began at `frame` (`period` long).
    mutating func end(at now: Double, frame: Double, period: Double) {
        open -= 1
        guard open == 0 else { return }
        // The display's clock moves the beginnings a little: half a period tells two frames apart.
        spent = (abs(frame - counted) < period / 2 ? spent : 0) + now - began
        counted = frame
        longestFrame = max(longestFrame, spent)
    }

    mutating func drew(_ seconds: Double) { longestDraw = max(longestDraw, seconds) }
    mutating func attached(_ seconds: Double) { attach += seconds }
    mutating func part(_ name: String, _ seconds: Double) { parts[name, default: 0] += seconds }
}
