import UIKit
import PencilKit

/// A page's canvas draws nothing past its page's edge, so while a stroke is being drawn on one page the part of it
/// that runs onto the next is drawn there from the touch, until the stroke lands and that page's canvas holds it
/// (see `PageCanvasView.guests`).
enum StrokeMirror {
    /// Where a touch went, in its page's points.
    struct Sample: Equatable {
        var location: CGPoint
        var time: TimeInterval
        var force: CGFloat
        var azimuth: CGFloat
        var altitude: CGFloat
    }

    /// The stroke `tool` is drawing along `samples`, as near as can be told before PencilKit has made it.
    static func stroke(along samples: [Sample], tool: PKInkingTool) -> PKStroke? {
        guard let start = samples.first?.time else { return nil }
        let points = samples.map { sample in
            PKStrokePoint(location: sample.location, timeOffset: sample.time - start, size: CGSize(width: tool.width, height: tool.width),
                          opacity: 1, force: sample.force > 0 ? sample.force : 1, azimuth: sample.azimuth, altitude: sample.altitude)
        }
        return PKStroke(ink: tool.ink, path: PKStrokePath(controlPoints: points, creationDate: Date()))
    }

    /// Whether any of the way lies past the page's edge by more than half the line.
    static func leavesPage(_ samples: [Sample], size: CGSize, width: CGFloat) -> Bool {
        let page = CGRect(origin: .zero, size: size).insetBy(dx: width / 2, dy: width / 2)
        return samples.contains { !page.contains($0.location) }
    }
}

/// Follows the touch PencilKit draws with on a canvas, never recognising, so what of the stroke runs past the page can
/// be drawn on the page beside it as it is drawn.
final class StrokeFollower: UIGestureRecognizer {
    /// Called as the touch moves, and once more when it lifts or is cancelled, with `ended` set.
    var onChange: ((StrokeFollower, _ ended: Bool) -> Void)?
    private(set) var samples: [StrokeMirror.Sample] = []
    private weak var followed: UITouch?

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    private func sample(_ touch: UITouch) -> StrokeMirror.Sample? {
        guard let view else { return nil }
        let zoom = max((view as? UIScrollView)?.zoomScale ?? 1, 0.01)
        let at = touch.preciseLocation(in: view)
        return StrokeMirror.Sample(location: CGPoint(x: at.x / zoom, y: at.y / zoom), time: touch.timestamp, force: touch.force,
                                   azimuth: touch.type == .pencil ? touch.azimuthAngle(in: view) : 0,
                                   altitude: touch.type == .pencil ? touch.altitudeAngle : .pi / 2)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard followed == nil, let touch = touches.first else { return }
        followed = touch
        samples = sample(touch).map { [$0] } ?? []
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let followed, touches.contains(followed) else { return }
        for part in event.coalescedTouches(for: followed) ?? [followed] {
            if let next = sample(part) { samples.append(next) }
        }
        onChange?(self, false)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        finish(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        finish(touches)
    }

    private func finish(_ touches: Set<UITouch>) {
        guard let followed, touches.contains(followed) else { return }
        self.followed = nil
        onChange?(self, true)
        state = .failed
    }

    override func reset() {
        followed = nil
        samples = []
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}
