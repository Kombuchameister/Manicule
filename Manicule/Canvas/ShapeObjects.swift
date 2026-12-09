import UIKit
import PencilKit

/// A shape on a page that a finger tap picks up as one object: what kind of shape it is, the strokes that draw it,
/// and any text boxes that go with it, such as the labels of a figure the assistant drew. The strokes are known by
/// when each was begun, which PencilKit keeps exactly through saving, undo, moves, turns and new colours, so the
/// record stays true while other ink comes and goes around it. It is kept in the page's manifest beside its items;
/// older builds keep it as a key they don't know, and the ink itself stays plain PencilKit strokes. A record whose
/// strokes are gone, erased or undone, matches nothing and is harmless; Redo brings the strokes back to it.
struct ShapeRecord: Hashable, Sendable {
    enum Kind: String, Sendable {
        case line, arrow, polyline, polygon, ellipse
        /// Many strokes and labels that select and move as one, with no points of their own to drag.
        case figure
    }

    var kind: Kind
    /// When each stroke was begun.
    var strokes: [Date]
    var items: [UUID] = []

    init(kind: Kind, strokes: [Date], items: [UUID] = []) {
        self.kind = kind
        self.strokes = strokes
        self.items = items
    }

    init(_ shape: SnappedShape, stroke: PKStroke) {
        self.init(kind: shape.recordKind, strokes: [stroke.path.creationDate])
    }

    init?(json: JSONValue) {
        guard let object = json.objectValue, let kind = object["kind"]?.stringValue.flatMap(Kind.init(rawValue:)),
              let stamps = object["strokes"]?.arrayValue?.compactMap(\.doubleValue), !stamps.isEmpty else { return nil }
        self.kind = kind
        strokes = stamps.map(Date.init(timeIntervalSinceReferenceDate:))
        items = object["items"]?.arrayValue?.compactMap(\.uuidValue) ?? []
    }

    var json: JSONValue {
        var object: [String: JSONValue] = ["kind": .string(kind.rawValue), "strokes": .array(strokes.map { .number($0.timeIntervalSinceReferenceDate) })]
        if !items.isEmpty { object["items"] = .array(items.map { .string($0.uuidString) }) }
        return .object(object)
    }

    /// A single shape's points can be dragged; a figure only moves, turns and resizes as a whole.
    var isSingle: Bool { kind != .figure && strokes.count == 1 }
}

extension SnappedShape {
    var recordKind: ShapeRecord.Kind {
        switch self {
        case .line: .line
        case .arrow: .arrow
        case .polyline: .polyline
        case .polygon: .polygon
        case .ellipse: .ellipse
        }
    }
}

extension NotebookPage {
    /// The shapes on the page that a tap picks up whole. Older builds keep them as an unknown key.
    var shapes: [ShapeRecord] {
        get { extra["shapes"]?.arrayValue?.compactMap(ShapeRecord.init(json:)) ?? [] }
        set {
            let unreadable = extra["shapes"]?.arrayValue?.filter { ShapeRecord(json: $0) == nil } ?? []
            let all = unreadable + newValue.map(\.json)
            extra["shapes"] = all.isEmpty ? nil : .array(all)
        }
    }
}

/// Finding a recorded shape under a touch, reading its geometry back from its stroke, and drawing it again reshaped.
/// Everything is in page points, with each stroke's transform applied.
enum ShapeObjects {
    /// The shape under `point`: its record and the places in `ink` of the strokes that draw it. A stroke counts when the
    /// point is within `reach` of its line. A stroke partly rubbed out by the eraser is no longer the shape it was.
    static func hit(at point: CGPoint, in ink: PKDrawing, records: [ShapeRecord], reach: CGFloat) -> (record: ShapeRecord, strokes: [Int])? {
        guard !records.isEmpty else { return nil }
        var owner: [Date: Int] = [:]
        for (index, record) in records.enumerated() { for stamp in record.strokes { owner[stamp] = index } }
        let strokes = ink.strokes
        for index in strokes.indices.reversed() {
            let stroke = strokes[index]
            guard stroke.mask == nil, let recordIndex = owner[stroke.path.creationDate],
                  stroke.renderBounds.insetBy(dx: -reach, dy: -reach).contains(point),
                  distance(from: point, to: stroke) <= reach + width(of: stroke) / 2 else { continue }
            let record = records[recordIndex]
            let middle = CGPoint(x: stroke.renderBounds.midX, y: stroke.renderBounds.midY)
            // A stroke copied without its record shares its stamp: the one nearest the stroke touched is taken.
            let picked = record.strokes.compactMap { stamp -> Int? in
                if stamp == stroke.path.creationDate { return index }
                return strokes.indices.filter { strokes[$0].path.creationDate == stamp && strokes[$0].mask == nil }.min { a, b in
                    distance(middle, strokes[a].renderBounds) < distance(middle, strokes[b].renderBounds)
                }
            }
            return (record, picked.sorted())
        }
        return nil
    }

    private static func distance(_ point: CGPoint, _ rect: CGRect) -> CGFloat {
        hypot(rect.midX - point.x, rect.midY - point.y)
    }

    /// How far a point is from the middle of a stroke's line.
    static func distance(from point: CGPoint, to stroke: PKStroke) -> CGFloat {
        let points = stroke.path.interpolatedPoints(by: .distance(4)).map { $0.location.applying(stroke.transform) }
        guard let first = points.first else { return .infinity }
        guard points.count > 1 else { return ShapeRecognizer.distance(point, first) }
        return zip(points, points.dropFirst()).reduce(CGFloat.infinity) { min($0, ShapeRecognizer.distance(point, toSegment: $1.0, $1.1)) }
    }

    /// How broad the stroke's line is on the page.
    static func width(of stroke: PKStroke) -> CGFloat {
        let t = stroke.transform
        return (stroke.path.first?.size.width ?? 0) * sqrt(abs(t.a * t.d - t.b * t.c))
    }

    // MARK: Reading a shape back

    /// The stroke's points on the page.
    static func points(of stroke: PKStroke) -> [CGPoint] {
        stroke.path.map { $0.location.applying(stroke.transform) }
    }

    /// The corners a shape's stroke passes through: each is given three times over, to keep it sharp.
    static func corners(of points: [CGPoint]) -> [CGPoint] {
        var corners: [CGPoint] = [], run = 0
        for (index, point) in points.enumerated() {
            if index > 0, ShapeRecognizer.distance(point, points[index - 1]) < 0.01 { run += 1 } else { run = 1 }
            if run == 3 { corners.append(point) }
        }
        return corners
    }

    /// What kind of shape a stroke drawn through a shape's points is: two corners make a line, a tip met twice an
    /// arrow, corners that come back to the first a polygon, even steps round with no corner an ellipse.
    static func kind(of stroke: PKStroke) -> ShapeRecord.Kind? {
        let points = points(of: stroke), corners = corners(of: points)
        if corners.isEmpty { return ellipse(through: points) != nil ? .ellipse : nil }
        if corners.count == 2 { return .line }
        if corners.count >= 4, let first = corners.first, let last = corners.last, ShapeRecognizer.distance(first, last) < 0.01 { return .polygon }
        if corners.count == 5, ShapeRecognizer.distance(corners[1], corners[3]) < 0.01 { return .arrow }
        return corners.count >= 3 ? .polyline : nil
    }

    /// The shape a recorded stroke draws now, wherever it has been moved, turned or stretched since.
    static func shape(of stroke: PKStroke, kind: ShapeRecord.Kind) -> SnappedShape? {
        let points = points(of: stroke)
        switch kind {
        case .line:
            let corners = corners(of: points)
            return corners.count == 2 ? .line(corners[0], corners[1]) : nil
        case .arrow:
            let corners = corners(of: points)
            guard corners.count == 5 else { return nil }
            let head = (ShapeRecognizer.distance(corners[1], corners[2]) + ShapeRecognizer.distance(corners[1], corners[4])) / 2
            return .arrow(corners[0], corners[1], head: head)
        case .polyline:
            let corners = corners(of: points)
            return corners.count >= 2 ? .polyline(corners) : nil
        case .polygon:
            var corners = corners(of: points)
            if corners.count > 1, let first = corners.first, let last = corners.last, ShapeRecognizer.distance(first, last) < 0.01 { corners.removeLast() }
            return corners.count >= 3 ? .polygon(corners) : nil
        case .ellipse:
            return ellipse(through: points)
        case .figure:
            return nil
        }
    }

    /// An ellipse's stroke goes once round it at even steps and three steps on, to join up. Moved, turned or stretched,
    /// it is still an ellipse, met at even steps of the angle that sweeps it: its middle is their average, and two
    /// half-diameters fall out of how they swing round, from which its radii and turn follow.
    static func ellipse(through points: [CGPoint]) -> SnappedShape? {
        let count = points.count - 3
        guard count >= 8 else { return nil }
        let round = Array(points.prefix(count))
        let middle = CGPoint(x: round.map(\.x).reduce(0, +) / CGFloat(count), y: round.map(\.y).reduce(0, +) / CGFloat(count))
        var u = CGVector.zero, v = CGVector.zero
        for (index, point) in round.enumerated() {
            let angle = 2 * CGFloat.pi * CGFloat(index) / CGFloat(count)
            u.dx += (point.x - middle.x) * cos(angle); u.dy += (point.y - middle.y) * cos(angle)
            v.dx += (point.x - middle.x) * sin(angle); v.dy += (point.y - middle.y) * sin(angle)
        }
        let factor = 2 / CGFloat(count)
        u = CGVector(dx: u.dx * factor, dy: u.dy * factor)
        v = CGVector(dx: v.dx * factor, dy: v.dy * factor)
        // The points stray from the ellipse those make no further than a hair, or it is some other closed curve.
        let fits = round.enumerated().allSatisfy { index, point in
            let angle = 2 * CGFloat.pi * CGFloat(index) / CGFloat(count)
            let expected = CGPoint(x: middle.x + u.dx * cos(angle) + v.dx * sin(angle), y: middle.y + u.dy * cos(angle) + v.dy * sin(angle))
            return ShapeRecognizer.distance(point, expected) < 0.5
        }
        guard fits else { return nil }
        let xx = u.dx * u.dx + v.dx * v.dx, yy = u.dy * u.dy + v.dy * v.dy, xy = u.dx * u.dy + v.dx * v.dy
        let mean = (xx + yy) / 2, spread = sqrt(((xx - yy) / 2) * ((xx - yy) / 2) + xy * xy)
        let major = sqrt(max(mean + spread, 0)), minor = sqrt(max(mean - spread, 0))
        guard major > 0.5 else { return nil }
        return .ellipse(center: middle, radii: CGSize(width: major, height: minor), rotation: 0.5 * atan2(2 * xy, xx - yy))
    }

    // MARK: Drawing it again

    /// The stroke redrawn through `shape`: its ink, its nib, its transform and when it was begun stay as they were,
    /// so it is still the same stroke to its record and its line keeps its weight.
    static func stroke(_ stroke: PKStroke, reshapedAs shape: SnappedShape) -> PKStroke? {
        guard let first = stroke.path.first, abs(stroke.transform.a * stroke.transform.d - stroke.transform.b * stroke.transform.c) > 1e-9 else { return nil }
        let back = stroke.transform.inverted()
        let locations = shape.controlPoints(startingNear: first.location.applying(stroke.transform))
        guard locations.count >= 2 else { return nil }
        let points = locations.enumerated().map { index, location in
            PKStrokePoint(location: location.applying(back), timeOffset: 0.005 * Double(index), size: first.size, opacity: first.opacity,
                          force: first.force, azimuth: first.azimuth, altitude: first.altitude, secondaryScale: first.secondaryScale)
        }
        var result = stroke
        result.path = PKStrokePath(controlPoints: points, creationDate: stroke.path.creationDate)
        return result
    }

    // MARK: Points to drag

    /// Whether a closed figure of four corners has them all square.
    static func isRectangle(_ corners: [CGPoint]) -> Bool {
        guard corners.count == 4 else { return false }
        return (0..<4).allSatisfy { index in
            let before = corners[(index + 3) % 4], here = corners[index], after = corners[(index + 1) % 4]
            let a = CGVector(dx: before.x - here.x, dy: before.y - here.y), b = CGVector(dx: after.x - here.x, dy: after.y - here.y)
            let lengths = hypot(a.dx, a.dy) * hypot(b.dx, b.dy)
            return lengths > 1e-6 && abs(a.dx * b.dx + a.dy * b.dy) / lengths < 0.02
        }
    }

    /// The points of a shape a finger can drag to reshape it: a line's or an arrow's ends, every corner of a polygon or
    /// a run of straight lines. An ellipse is stretched by the sides of its box instead.
    static func grips(of shape: SnappedShape) -> [CGPoint] {
        switch shape {
        case .line(let a, let b), .arrow(let a, let b, _): [a, b]
        case .polyline(let corners), .polygon(let corners): corners
        case .ellipse: []
        }
    }

    /// The handles on the box that go with a shape. A line's ends do what the box's tabs and bars would; a rectangle's
    /// corners resize it, so its box keeps only the bars and the knob.
    static func handles(for shape: SnappedShape?) -> Set<InkHandle> {
        switch shape {
        case .line, .arrow: [.knob]
        case .polygon(let corners) where isRectangle(corners): [.top, .bottom, .left, .right, .knob]
        default: Set(InkHandle.allCases)
        }
    }

    /// How far the box round a shape stands turned: along a line, along a rectangle's sides or an ellipse's axes.
    static func turn(of shape: SnappedShape?) -> CGFloat {
        func within(_ angle: CGFloat, _ period: CGFloat) -> CGFloat {
            var angle = angle.remainder(dividingBy: period)
            if angle <= -period / 2 + 1e-9 { angle += period }
            return abs(angle) < 1e-6 ? 0 : angle
        }
        switch shape {
        case .line(let a, let b), .arrow(let a, let b, _): return within(atan2(b.y - a.y, b.x - a.x), .pi)
        case .polygon(let corners) where isRectangle(corners): return within(atan2(corners[1].y - corners[0].y, corners[1].x - corners[0].x), .pi / 2)
        case .ellipse(_, _, let rotation): return within(rotation, .pi / 2)
        default: return 0
        }
    }

    /// The shape with grip `index` dragged to `point`. A line's end is made level or upright when it is nearly so; a
    /// rectangle's corner resizes it from the opposite corner, and it stays a rectangle; any other corner goes where it is dragged.
    static func reshaped(_ shape: SnappedShape, dragging index: Int, to point: CGPoint) -> SnappedShape {
        switch shape {
        case .line(let a, let b):
            return index == 0 ? .line(ShapeRecognizer.squared(end: point, keepingStart: b), b) : .line(a, ShapeRecognizer.squared(end: point, keepingStart: a))
        case .arrow(let tail, let tip, let head):
            return index == 0 ? .arrow(ShapeRecognizer.squared(end: point, keepingStart: tip), tip, head: head)
                : .arrow(tail, ShapeRecognizer.squared(end: point, keepingStart: tail), head: head)
        case .polyline(var corners):
            guard corners.indices.contains(index) else { return shape }
            corners[index] = point
            return .polyline(corners)
        case .polygon(var corners):
            guard corners.indices.contains(index) else { return shape }
            if isRectangle(corners), let resized = rectangle(corners, dragging: index, to: point) { return .polygon(resized) }
            corners[index] = point
            return .polygon(corners)
        case .ellipse:
            return shape
        }
    }

    /// A rectangle's corner dragged: the opposite corner stays, the sides keep their directions, and it is never
    /// narrower than a couple of points.
    private static func rectangle(_ corners: [CGPoint], dragging index: Int, to point: CGPoint) -> [CGPoint]? {
        let held = corners[(index + 2) % 4], dragged = corners[index]
        let side = CGVector(dx: corners[1].x - corners[0].x, dy: corners[1].y - corners[0].y)
        let length = hypot(side.dx, side.dy)
        guard length > 1e-6 else { return nil }
        let along = CGVector(dx: side.dx / length, dy: side.dy / length), across = CGVector(dx: -along.dy, dy: along.dx)
        func coordinates(_ p: CGPoint) -> (CGFloat, CGFloat) {
            let d = CGVector(dx: p.x - held.x, dy: p.y - held.y)
            return (d.dx * along.dx + d.dy * along.dy, d.dx * across.dx + d.dy * across.dy)
        }
        let (width, height) = coordinates(dragged), (toX, toY) = coordinates(point)
        guard abs(width) > 1e-6, abs(height) > 1e-6 else { return nil }
        func least(_ value: CGFloat, sign: CGFloat) -> CGFloat { abs(value) < 2 ? 2 * (sign < 0 ? -1 : 1) : value }
        let sx = least(toX, sign: width) / width, sy = least(toY, sign: height) / height
        return corners.map { corner in
            let (x, y) = coordinates(corner)
            let nx = x * sx, ny = y * sy
            return CGPoint(x: held.x + nx * along.dx + ny * across.dx, y: held.y + nx * along.dy + ny * across.dy)
        }
    }
}

/// Holds back PencilKit's own taps on handwriting while a fingertip lands on a shape it can pick up, so the tap
/// selects the shape without the canvas's Select All and Insert Space menu opening over it. Anywhere else it fails
/// at once and PencilKit's taps go on as before.
final class ShapeTapGuard: UIGestureRecognizer {
    /// The names PencilKit gives the recognisers whose tap opens that menu.
    static let guardedNames: Set<String> = ["com.apple.PencilKit.noOpTap", "com.apple.PencilKit.progressiveTaps"]
    /// Whether a touch landed on a shape a tap would pick up.
    var isOnShape: ((UITouch) -> Bool)?

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    /// Makes every guarded tap in `view` wait for this guard. Returns how many were found.
    @discardableResult
    func guardTaps(in view: UIView) -> Int {
        var found = 0
        for recognizer in view.gestureRecognizers ?? [] where recognizer.name.map(Self.guardedNames.contains) == true {
            recognizer.require(toFail: self)
            found += 1
        }
        return view.subviews.reduce(found) { $0 + guardTaps(in: $1) }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard state == .possible else { return }
        let touch = (event.allTouches ?? touches).count == 1 ? touches.first : nil
        state = touch.map { $0.type != .pencil && isOnShape?($0) == true } == true ? .began : .failed
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if state == .began || state == .changed { state = .ended } else if state == .possible { state = .failed }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        if state == .began || state == .changed { state = .cancelled } else if state == .possible { state = .failed }
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}

/// What a picked closed shape can be turned into from its card. The new shape fills the same box, at the same turn.
enum ShapeChoice: String, CaseIterable, Identifiable, Sendable {
    case rectangle, ellipse, triangle, star, diamond, hexagon

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .rectangle: "square"
        case .ellipse: "circle"
        case .triangle: "triangle"
        case .star: "star"
        case .diamond: "diamond"
        case .hexagon: "hexagon"
        }
    }

    var displayName: String {
        switch self {
        case .rectangle: String(localized: "Rectangle")
        case .ellipse: String(localized: "Ellipse")
        case .triangle: String(localized: "Triangle")
        case .star: String(localized: "Star")
        case .diamond: String(localized: "Diamond")
        case .hexagon: String(localized: "Hexagon")
        }
    }

    var recordKind: ShapeRecord.Kind { self == .ellipse ? .ellipse : .polygon }

    /// The style a shape reads as, if it is one of these; any other closed figure is shown with none chosen.
    init?(_ shape: SnappedShape) {
        switch shape {
        case .ellipse: self = .ellipse
        case .polygon(let corners):
            switch corners.count {
            case 3: self = .triangle
            case 4: self = ShapeObjects.isRectangle(corners) ? .rectangle : .diamond
            case 6: self = .hexagon
            case 10: self = .star
            default: return nil
            }
        default: return nil
        }
    }

    /// The shape in a box of `size` about `center`, turned by `turn`.
    func shape(center: CGPoint, size: CGSize, turn: CGFloat) -> SnappedShape {
        let w = max(size.width, 4) / 2, h = max(size.height, 4) / 2
        if self == .ellipse { return .ellipse(center: center, radii: CGSize(width: w, height: h), rotation: turn) }
        let local: [CGPoint] = switch self {
        case .rectangle: [CGPoint(x: -w, y: -h), CGPoint(x: w, y: -h), CGPoint(x: w, y: h), CGPoint(x: -w, y: h)]
        case .triangle: [CGPoint(x: 0, y: -h), CGPoint(x: w, y: h), CGPoint(x: -w, y: h)]
        case .diamond: [CGPoint(x: 0, y: -h), CGPoint(x: w, y: 0), CGPoint(x: 0, y: h), CGPoint(x: -w, y: 0)]
        case .hexagon: [CGPoint(x: -w, y: 0), CGPoint(x: -w / 2, y: -h), CGPoint(x: w / 2, y: -h),
                        CGPoint(x: w, y: 0), CGPoint(x: w / 2, y: h), CGPoint(x: -w / 2, y: h)]
        case .star:
            // Five points, the top one upright, with the inner corners where a regular star has them.
            (0..<10).map { index in
                let angle = -CGFloat.pi / 2 + CGFloat(index) * .pi / 5, reach: CGFloat = index.isMultiple(of: 2) ? 1 : 0.382
                // A regular star reaches from -1 to cos 36° up and down: it is stretched to fill the box.
                return CGPoint(x: cos(angle) * reach * w / cos(.pi / 10), y: (sin(angle) * reach + 0.0955) * h * 2 / 1.809)
            }
        case .ellipse: []
        }
        let spin = CGAffineTransform(rotationAngle: turn)
        return .polygon(local.map { $0.applying(spin) }.map { CGPoint(x: $0.x + center.x, y: $0.y + center.y) })
    }
}

extension ShapeObjects {
    /// The box a shape fills, measured along its own turn: its middle, its size, and the turn.
    static func box(of shape: SnappedShape) -> (center: CGPoint, size: CGSize, turn: CGFloat) {
        if case .ellipse(let center, let radii, let rotation) = shape {
            return (center, CGSize(width: radii.width * 2, height: radii.height * 2), rotation)
        }
        let points = grips(of: shape), turn = self.turn(of: shape)
        guard !points.isEmpty else { return (.zero, .zero, 0) }
        let back = CGAffineTransform(rotationAngle: -turn)
        let local = points.map { $0.applying(back) }
        let xs = local.map(\.x), ys = local.map(\.y)
        let minX = xs.min()!, maxX = xs.max()!, minY = ys.min()!, maxY = ys.max()!
        let middle = CGPoint(x: (minX + maxX) / 2, y: (minY + maxY) / 2).applying(CGAffineTransform(rotationAngle: turn))
        return (middle, CGSize(width: maxX - minX, height: maxY - minY), turn)
    }
}

/// Calls `touchedDown` as a touch lands, and never recognises: for stopping PencilKit's ink the moment the Pencil
/// lands somewhere a tap means something else.
final class TouchDownGuard: UIGestureRecognizer {
    var touchedDown: ((UITouch) -> Void)?

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if (event.allTouches ?? touches).count == 1, let touch = touches.first { touchedDown?(touch) }
        state = .failed
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}
