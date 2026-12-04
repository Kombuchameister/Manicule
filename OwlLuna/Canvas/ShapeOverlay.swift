import UIKit
import PencilKit

/// Lies over the pages while a shape is picked from the strip over the tray: it takes the drags, so the canvases
/// underneath draw nothing, and shows the shape in the pen's ink as it is dragged out.
final class ShapeOverlay: UIView {
    /// Whether a touch at a point should go to what lies under the overlay, such as a selected picture's handles.
    var passesThrough: ((CGPoint) -> Bool)?

    private let outline = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isAccessibilityElement = false
        outline.fillColor = nil
        outline.lineCap = .round
        outline.lineJoin = .round
        layer.addSublayer(outline)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        super.point(inside: point, with: event) && passesThrough?(point) != true
    }

    /// Shows the shape through `points`, given in this view's own points.
    func show(_ points: [CGPoint], color: UIColor, width: CGFloat) {
        let path = CGMutablePath()
        path.addLines(between: points)
        CATransaction.withoutActions {
            outline.path = path
            outline.strokeColor = color.cgColor
            outline.lineWidth = width
        }
    }

    func clear() {
        outline.path = nil
    }
}

extension ShapeSnap {
    /// A shape drawn with `tool`, in its ink and about as broad as its strokes by hand, from the corner nearest `start`.
    static func stroke(_ shape: SnappedShape, tool: PKInkingTool, startingNear start: CGPoint) -> PKStroke {
        stroke(through: shape.controlPoints(startingNear: start), tool: tool)
    }

    /// A stroke of `tool` through `locations`, in its ink and about as broad as its strokes by hand.
    static func stroke(through locations: [CGPoint], tool: PKInkingTool) -> PKStroke {
        let size = CGSize(width: pointSize(for: tool), height: pointSize(for: tool))
        let points = locations.enumerated().map { index, location in
            PKStrokePoint(location: location, timeOffset: 0.005 * Double(index), size: size, opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }
        return PKStroke(ink: PKInk(tool.inkType, color: tool.color), path: PKStrokePath(controlPoints: points, creationDate: Date()))
    }

    /// PencilKit draws a pen's, fineliner's or fountain pen's nib 2 pt narrower all round than its points: a pen's shape is
    /// drawn as wide as it is set, and never finer than a stroke by hand, and the others at the size a stroke by hand records.
    static func pointSize(for tool: PKInkingTool) -> CGFloat {
        switch tool.inkType {
        case .pen: max(tool.width / 2 + 2, 3)
        case .monoline: tool.width + 2
        case .fountainPen: 2.2 + 0.57 * tool.width
        default: tool.width
        }
    }

    /// How broad a shape drawn with `tool` comes out, for the outline shown while it is dragged.
    static func drawnWidth(for tool: PKInkingTool) -> CGFloat {
        switch tool.inkType {
        case .pen, .monoline, .fountainPen: max(2 * (pointSize(for: tool) - 2), 1)
        default: max(tool.width, 1)
        }
    }
}

/// A shape picked from the strip over the tray, drawn from where a drag starts to where it ends.
enum ShapeKind: String, CaseIterable, Identifiable, Sendable {
    case line, arrow, circle, rectangle, triangle
    var id: String { rawValue }

    var title: String {
        switch self {
        case .line: String(localized: "Line")
        case .arrow: String(localized: "Arrow")
        case .circle: String(localized: "Circle")
        case .rectangle: String(localized: "Rectangle")
        case .triangle: String(localized: "Triangle")
        }
    }

    var symbol: String {
        switch self {
        case .line: "line.diagonal"
        case .arrow: "arrow.up.right"
        case .circle: "circle"
        case .rectangle: "rectangle"
        case .triangle: "triangle"
        }
    }

    /// A circle is the ellipse in the drag's box, and a true circle when the box is nearly square. A triangle
    /// stands on the box's foot. A line or an arrow nearly level or upright is made so by moving its end, never
    /// its start; an arrow points where the drag ends, its head larger for a wider pen.
    func shape(from a: CGPoint, to b: CGPoint, width: CGFloat = 0) -> SnappedShape {
        let box = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
        switch self {
        case .line:
            return .line(a, ShapeRecognizer.squared(end: b, keepingStart: a))
        case .arrow:
            let tip = ShapeRecognizer.squared(end: b, keepingStart: a)
            return .arrow(a, tip, head: min(14 + 3 * width, ShapeRecognizer.distance(a, tip) / 3))
        case .circle:
            var radii = CGSize(width: box.width / 2, height: box.height / 2)
            if abs(radii.width - radii.height) < 0.14 * max(radii.width, radii.height) {
                radii = CGSize(width: (radii.width + radii.height) / 2, height: (radii.width + radii.height) / 2)
            }
            return .ellipse(center: CGPoint(x: box.midX, y: box.midY), radii: radii, rotation: 0)
        case .rectangle:
            return .polygon([CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.minY),
                             CGPoint(x: box.maxX, y: box.maxY), CGPoint(x: box.minX, y: box.maxY)])
        case .triangle:
            return .polygon([CGPoint(x: box.midX, y: box.minY), CGPoint(x: box.maxX, y: box.maxY), CGPoint(x: box.minX, y: box.maxY)])
        }
    }
}

extension SnappedShape {
    /// A closed figure: a polygon or an ellipse.
    var isClosed: Bool {
        switch self {
        case .polygon, .ellipse: true
        case .line, .arrow, .polyline: false
        }
    }
}

/// A shape a stroke was straightened into while the pen is still down, which the pen goes on dragging until it lifts.
struct HeldShape {
    let pageID: UUID
    /// The page's frame in the stack.
    let frame: CGRect
    let tool: PKInkingTool
    let color: UIColor
    /// The shape as it snapped, in the page's points.
    let outline: [CGPoint]
    /// Where the pen was when it snapped.
    let grip: CGPoint
    let name: String
    let isClosed: Bool
    let preview: ShapeOverlay
    /// Where the pen is now.
    var pen: CGPoint?

    /// The shape as the pen has dragged it since: the grip follows the pen. An open shape turns and stretches about its
    /// start; a closed one grows and shrinks about its middle, never turning, so a box stays square to the page.
    var adjusted: [CGPoint] { Self.adjusted(outline, isClosed: isClosed, grip: grip, pen: pen) }

    static func adjusted(_ outline: [CGPoint], isClosed: Bool, grip: CGPoint, pen: CGPoint?) -> [CGPoint] {
        guard let pen, let first = outline.first, hypot(pen.x - grip.x, pen.y - grip.y) > TouchRests.slop else { return outline }
        if isClosed {
            let box = ShapeRecognizer.bounds(of: outline), middle = CGPoint(x: box.midX, y: box.midY)
            let from = hypot(grip.x - middle.x, grip.y - middle.y)
            guard from > 4 else { return outline }
            let scale = max(hypot(pen.x - middle.x, pen.y - middle.y) / from, 0.1)
            return outline.map { CGPoint(x: middle.x + ($0.x - middle.x) * scale, y: middle.y + ($0.y - middle.y) * scale) }
        }
        let from = CGPoint(x: grip.x - first.x, y: grip.y - first.y), to = CGPoint(x: pen.x - first.x, y: pen.y - first.y)
        let length = hypot(from.x, from.y)
        guard length > 4 else { return outline }
        let scale = hypot(to.x, to.y) / length, turn = atan2(to.y, to.x) - atan2(from.y, from.x)
        let c = scale * cos(turn), s = scale * sin(turn)
        return outline.map {
            let x = $0.x - first.x, y = $0.y - first.y
            return CGPoint(x: first.x + c * x - s * y, y: first.y + s * x + c * y)
        }
    }
}
