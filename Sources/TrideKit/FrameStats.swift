/// Frame statistics a host reads from its scene (`TrideKitScene.frameStats()`): what the view the scene is shown
/// in drew, what Filament skipped because the GPU was behind, how late the main thread woke the view, how often the
/// background step was not ready, and the GPU time and dynamic resolution scale Filament reports.
///
/// ## Public API
/// - `TrideFrameStats` — the numbers, the same fields and meaning as the Android bridge's.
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
/// - Counting costs a few integer additions a frame; the GPU time and the scale are read when the host asks.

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

    public init(
        framesDrawn: Int,
        framesDroppedByGpu: Int,
        vsyncsMissed: Int,
        stepsLate: Int,
        gpuMillis: Double?,
        targetFrameMillis: Double,
        resolutionScaleX: Float,
        resolutionScaleY: Float
    ) {
        self.framesDrawn = framesDrawn
        self.framesDroppedByGpu = framesDroppedByGpu
        self.vsyncsMissed = vsyncsMissed
        self.stepsLate = stepsLate
        self.gpuMillis = gpuMillis
        self.targetFrameMillis = targetFrameMillis
        self.resolutionScaleX = resolutionScaleX
        self.resolutionScaleY = resolutionScaleY
    }
}
