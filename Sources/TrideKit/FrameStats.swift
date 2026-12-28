/// Frame statistics a host reads from its scene (`TrideKitScene.frameStats()`): what the view the scene is shown
/// in drew, what Filament skipped because the GPU was behind, how late the main thread woke the view, how often the
/// background step was not ready, the GPU time and dynamic resolution scale Filament reports, the GPU time of each
/// frame and the core's tick time added up, and where the adaptive-load policy stands.
///
/// ## Public API
/// - `TrideFrameStats` — the numbers, the same fields and meaning as the Android bridge's.
/// - `TrideKitAdaptationReason`, `TrideKitBottleneck` — why the policy's level is what it is, and the side the
///   frame losses show (`TrideKitScene+Adaptation.swift`).
///
/// ## Non-obvious constraints
/// - The counts live in the view's bridge (`FilamentBridge.frameCounts`) and start at zero whenever a scene
///   attaches: they only grow, so a host takes the difference of two reads over the window it wants, and a
///   second reader steals nothing.
/// - `vsyncsMissed` counts the display periods by which a due frame came after the vsync the draw rate would
///   have drawn it on (`FramePacer.lateVsyncs` through `DrawPacer`): a rate that does not divide the screen's
///   and a low rate are on time by construction; a view with nothing to draw counts nothing.
/// - `gpuMillis` is the GPU time at the clock the GPU ran at: it can fall while the frame rate falls, and on the
///   shared engine the view drawn second carries its neighbour's work. It is no measure of spare capacity.
/// - `gpuFramesTimed` / `gpuMillisTotal`: the view reads Filament's frame history after each frame drawn; a
///   frame's time arrives two or more frames late, so a window's last frames count in the next one, and a view
///   that stopped drawing shows its last frames when it draws again. The first show does not stop before that: a
///   scene new to a view, playing or not, is drawn until a frame of it is timed, 30 frames at most.
/// - Counting costs a few integer additions a frame and one read of Filament's frame history; `gpuMillis` and
///   the scale are read when the host asks.

import Foundation

/// The frames of the view the scene is shown in, since that view took the scene.
public struct TrideFrameStats: Equatable, Sendable {
    /// Frames handed to Filament.
    public let framesDrawn: Int
    /// Frames Filament skipped because the GPU had not finished the ones before (`beginFrame`
    /// answered false): the GPU is behind.
    public let framesDroppedByGpu: Int
    /// Display periods by which frames that were due came late: the main thread is behind.
    public let vsyncsMissed: Int
    /// Wakes that found the scene's background step unfinished (always 0 with `tickMode` `.mainThread`).
    public let stepsLate: Int
    /// GPU time of the last frame Filament timed (the median of its recent frames), in ms, at the clock the
    /// GPU ran at; `nil` before three frames were timed. Not spare capacity: a GPU that speeds its clock up
    /// under load shows a smaller number, and with several views on screen the one drawn second includes its
    /// neighbour's work (do not add the views' numbers).
    public let gpuMillis: Double?
    /// The frame time the view aims at: `1000 × interval / refreshRate` of its draw rate on its display, as
    /// Filament's dynamic resolution aims at it.
    public let targetFrameMillis: Double
    /// The share of the view's width dynamic resolution drew the last frame at; 1 when it is off.
    public let resolutionScaleX: Float
    /// The same for the height.
    public let resolutionScaleY: Float
    /// The adaptive-load level the scene draws at (`TrideKitScene.adaptation`): 0 = nothing lowered, always 0
    /// while adaptation is off.
    public let adaptationLevel: Int
    /// Why the level is what it is: `.none` at level 0.
    public let adaptationReason: TrideKitAdaptationReason
    /// The side the frame losses of the last 2 s show, as the policy last saw them; `.unseen` while adaptation
    /// is off (nothing is fed then) or no side loses alone.
    public let bottleneck: TrideKitBottleneck
    /// Frames of this view Filament timed on the GPU, each once (its `FrameInfo.gpuFrameDuration` above 0). Above 0
    /// the GPU has finished a frame of the scene in this view, for a scene that stands too: the moment to take a poster
    /// off once the app has shown the scene before. The first time, a frame goes without what its shaders are still
    /// compiled for, and is counted: the picture of a heavy scene may come seconds after it. Wait for it 10 s at most: a
    /// view that is not on the screen draws nothing and counts none.
    public let gpuFramesTimed: Int
    /// The GPU time of those frames added up, in ms; `nil` until one was timed, and always on a backend that
    /// times none. The mean GPU time of a frame over a window is the difference of two reads over the
    /// difference of `gpuFramesTimed` (none when that is 0). The same caveats as `gpuMillis`: the time at the
    /// clock the GPU ran at, and the view drawn second on the shared engine carries its neighbour's work.
    public let gpuMillisTotal: Double?
    /// Ticks of the scene's loop that reached this view: with `tickMode` `.background` each frame the
    /// background step finished and the view applied (a failed tick counts with 0 ms), with `.mainThread` each
    /// tick of a wake. `tickOnce`, `advance` and `reset` are not counted.
    public let ticks: Int
    /// The time the core spent in those ticks, in ms, by the clock, on the thread that ran them.
    public let tickMillis: Double

    public init(
        framesDrawn: Int,
        framesDroppedByGpu: Int,
        vsyncsMissed: Int,
        stepsLate: Int,
        gpuMillis: Double?,
        targetFrameMillis: Double,
        resolutionScaleX: Float,
        resolutionScaleY: Float,
        adaptationLevel: Int = 0,
        adaptationReason: TrideKitAdaptationReason = .none,
        bottleneck: TrideKitBottleneck = .unseen,
        gpuFramesTimed: Int = 0,
        gpuMillisTotal: Double? = nil,
        ticks: Int = 0,
        tickMillis: Double = 0
    ) {
        self.framesDrawn = framesDrawn
        self.framesDroppedByGpu = framesDroppedByGpu
        self.vsyncsMissed = vsyncsMissed
        self.stepsLate = stepsLate
        self.gpuMillis = gpuMillis
        self.targetFrameMillis = targetFrameMillis
        self.resolutionScaleX = resolutionScaleX
        self.resolutionScaleY = resolutionScaleY
        self.adaptationLevel = adaptationLevel
        self.adaptationReason = adaptationReason
        self.bottleneck = bottleneck
        self.gpuFramesTimed = gpuFramesTimed
        self.gpuMillisTotal = gpuMillisTotal
        self.ticks = ticks
        self.tickMillis = tickMillis
    }
}

/// Why the adaptive-load level is what it is (`TrideFrameStats.adaptationReason`).
public enum TrideKitAdaptationReason: String, Sendable, Equatable {
    /// Level 0: nothing lowered.
    case none
    /// The device's heat (`ProcessInfo.thermalState`).
    case heat
    /// Frame losses on the CPU side (late background steps, missed vsyncs), on the GPU side, or on both.
    case cpu
    case gpu
    case losses
    /// The app's level (`TrideKitScene.adaptationLevel`).
    case manual
}

/// The side the frame losses show (`TrideFrameStats.bottleneck`).
public enum TrideKitBottleneck: String, Sendable, Equatable {
    /// No losses, or both sides lose.
    case unseen
    /// Late background steps or missed vsyncs: the scene's logic or the main thread.
    case cpu
    /// Frames the GPU dropped.
    case gpu
}
