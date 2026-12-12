/// How far a scene view stands from the screen — what it draws and what GPU memory it keeps. The
/// core decides it (`screenPlace`, with the band between 1.0 and 1.25 screens): the view
/// hands its place and follows the answer.
///
/// ## API (module-internal; `SceneViewCoordinator.place(_:)` asks the core on every display frame)
/// - `ScreenDistance` — the core's `TrideScreenDistance`: on screen — draws; near — draws nothing,
///   keeps its swap chain and renderer (coming back costs nothing); far — gives them back, the layer
///   keeps its last frame. On a memory warning near views give them back too and far ones shrink
///   their layer (the last frame goes: more than a screen away, they come back in time).
/// - `ScreenDistance.place(frame:screen:shown:)` — the core's input: the view's frame against the
///   screen it shows on (both in window coordinates) and the platform's verdict (`nil`: it cannot
///   tell, the rectangles decide).
///
/// ## Non-obvious constraints
/// - An empty frame or screen (before the first layout) counts as on screen unless the platform
///   says the view hides, and leaves the band's memory as it was.

import CoreGraphics
import TrideCore

typealias ScreenDistance = TrideScreenDistance

extension TrideScreenDistance {
    /// `frame` against `screen`, both in one coordinate space: the core counts from the screen's origin.
    static func place(frame: CGRect, screen: CGRect, shown: Bool?) -> TrideViewPlace {
        TrideViewPlace(
            x: Double(frame.minX - screen.minX), y: Double(frame.minY - screen.minY),
            width: Double(frame.width), height: Double(frame.height),
            windowWidth: Double(screen.width), windowHeight: Double(screen.height),
            shown: shown
        )
    }
}
