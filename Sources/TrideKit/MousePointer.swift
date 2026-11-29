/// The mouse of a macOS scene view as the scene's pointer — the rule `SceneMetalNSView` follows, as
/// `FingerPhase` is the finger's on iOS.
///
/// ## Public API
/// None: `MousePointer` is internal to TrideKit (unit-tested without AppKit events).
///
/// ## Non-obvious constraints
/// - The same rule as the web player's mouse (`packages/bridges/web/src/pointer-forwarding.ts`): a
///   press of the primary button starts in the view and is held — its drags reach the scene wherever
///   they go, unclamped, and its release ends it; a release outside the view is `up` then `cancel`
///   (the pointer is no longer over the scene). One pointer at a time.
/// - Without a press the mouse hovers: its moves reach the scene only while the scene's loop runs
///   (a stopped loop resolves nothing, its input would only queue), clamped to the view.
/// - The mouse leaving the view with no press is `cancel`, once (the core's "pointer left").

import CoreGraphics

#if canImport(TrideCore)
import TrideCore

/// The pointer phases one mouse event sends the scene, and where.
struct MousePointer {
    /// A press is held (its drags and release belong to the scene).
    private(set) var pressed = false
    /// The scene holds the pointer (pressed or hovering) and has to hear it leave.
    private(set) var present = false

    /// The primary button went down at `point` (view points from the top-left).
    mutating func down(at point: CGPoint) -> [(TridePointerPhase, CGPoint)] {
        guard !pressed else { return [] }
        pressed = true
        return emit([.down], point)
    }

    /// The pressed mouse moved, inside the view or not.
    mutating func drag(to point: CGPoint) -> [(TridePointerPhase, CGPoint)] {
        pressed ? emit([.move], point) : []
    }

    /// The primary button went up at `point`; `inside` = the point is over the view.
    mutating func up(at point: CGPoint, inside: Bool) -> [(TridePointerPhase, CGPoint)] {
        guard pressed else { return [] }
        pressed = false
        return emit(inside ? [.up] : [.up, .cancel], point)
    }

    /// The mouse moved with no press; `ticking` = the scene's loop runs; `bounds` = the view's.
    mutating func hover(to point: CGPoint, ticking: Bool, bounds: CGRect) -> [(TridePointerPhase, CGPoint)] {
        guard !pressed, ticking else { return [] }
        let clamped = CGPoint(x: min(max(point.x, bounds.minX), bounds.maxX),
                              y: min(max(point.y, bounds.minY), bounds.maxY))
        return emit([.move], clamped)
    }

    /// The mouse left the view; a held press keeps the pointer.
    mutating func exit(at point: CGPoint) -> [(TridePointerPhase, CGPoint)] {
        guard !pressed, present else { return [] }
        return emit([.cancel], point)
    }

    /// The scene loses the pointer without a mouse event (another scene, `handlesTouches` off, the
    /// view leaving its window): it hears it leave, once.
    mutating func release(at point: CGPoint) -> [(TridePointerPhase, CGPoint)] {
        let held = pressed || present
        pressed = false
        return held ? emit([.cancel], point) : []
    }

    private mutating func emit(_ phases: [TridePointerPhase], _ point: CGPoint) -> [(TridePointerPhase, CGPoint)] {
        if let last = phases.last { present = last != .cancel }
        return phases.map { ($0, point) }
    }
}

#endif
