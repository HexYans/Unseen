import CoreGraphics

/// The moving corner of one drag can attach to screen and window boundaries.
/// Each axis holds its edge past the acquisition distance, so small reversals
/// at the threshold do not repeatedly snap the corner in and out.
struct SelectionSnapping {
    private static let acquireDistance: CGFloat = 6
    private static let releaseDistance: CGFloat = 10

    private var horizontal: Axis
    private var vertical: Axis

    init(targets: [CGRect]) {
        let visible = targets.filter { !$0.isEmpty }
        horizontal = Axis(edges: visible.flatMap { [$0.minX, $0.maxX, $0.midX] })
        vertical = Axis(edges: visible.flatMap { [$0.minY, $0.maxY, $0.midY] })
    }

    mutating func snap(_ point: CGPoint, from origin: CGPoint) -> CGPoint {
        CGPoint(x: horizontal.snap(point.x, from: origin.x),
                y: vertical.snap(point.y, from: origin.y))
    }

    private struct Axis {
        let edges: [CGFloat]
        var held: CGFloat?

        mutating func snap(_ point: CGFloat, from origin: CGFloat) -> CGFloat {
            let direction = point - origin
            // A nearby target must not swallow a narrow strip or flip it across the anchor.
            guard abs(direction) > acquireDistance else {
                held = nil
                return point
            }
            if let held, (held - origin) * direction > 0, abs(point - held) <= releaseDistance {
                return held
            }

            held = nil
            var bestDistance: CGFloat = .infinity
            for edge in edges where (edge - origin) * direction > 0 {
                let distance = abs(point - edge)
                if distance <= acquireDistance, distance < bestDistance {
                    held = edge
                    bestDistance = distance
                }
            }
            return held ?? point
        }
    }
}
