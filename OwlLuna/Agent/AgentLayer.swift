import UIKit
import PencilKit

/// Something the tutor drew, in page points. It stays on a layer of its own, over the page, until it is kept or dismissed.
struct AgentMark: Identifiable, Hashable, Sendable {
    enum Shape: Hashable, Sendable {
        /// Words, with TeX between dollar signs, set from `origin` (top left) across `width`.
        case text(String, origin: CGPoint, width: CGFloat, size: CGFloat)
        case line(from: CGPoint, to: CGPoint, arrow: Bool)
        case ellipse(CGRect)
        case rectangle(CGRect)
        case highlight(CGRect)
        case path([CGPoint])

        func offset(by d: CGSize) -> Shape {
            func moved(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x + d.width, y: p.y + d.height) }
            switch self {
            case .text(let string, let origin, let width, let size): return .text(string, origin: moved(origin), width: width, size: size)
            case .line(let from, let to, let arrow): return .line(from: moved(from), to: moved(to), arrow: arrow)
            case .ellipse(let rect): return .ellipse(rect.offsetBy(dx: d.width, dy: d.height))
            case .rectangle(let rect): return .rectangle(rect.offsetBy(dx: d.width, dy: d.height))
            case .highlight(let rect): return .highlight(rect.offsetBy(dx: d.width, dy: d.height))
            case .path(let points): return .path(points.map(moved))
            }
        }
    }

    let id: String
    var shape: Shape

    static let ink = UIColor(hex: 0xD2452F)
    static let wash = UIColor(hex: 0xF2C230, alpha: 0.35)
    static let lineWidth: CGFloat = 2.5
    static let headLength: CGFloat = 14

    var textBox: TextBox? {
        guard case .text(let string, _, _, let size) = shape else { return nil }
        return TextBox(string: string, fontSize: size, tint: .tomato)
    }

    /// The text's box on the page, its height following the words.
    var textRect: CGRect? {
        guard case .text(_, let origin, let width, _) = shape, let box = textBox else { return nil }
        return CGRect(x: origin.x, y: origin.y, width: width, height: box.height(width: width))
    }

    /// Each line drawn, as points: an arrow is its shaft and the two strokes of its head.
    var polylines: [[CGPoint]] {
        switch shape {
        case .text, .highlight:
            return []
        case .line(let from, let to, let arrow):
            guard arrow else { return [[from, to]] }
            let angle = atan2(to.y - from.y, to.x - from.x)
            let wing = { (turn: CGFloat) in
                CGPoint(x: to.x - Self.headLength * cos(angle + turn), y: to.y - Self.headLength * sin(angle + turn))
            }
            return [[from, to], [wing(.pi / 7), to, wing(-.pi / 7)]]
        case .ellipse(let rect):
            let steps = 64
            return [(0...steps).map { step in
                let t = CGFloat(step) / CGFloat(steps) * 2 * .pi
                return CGPoint(x: rect.midX + rect.width / 2 * cos(t), y: rect.midY + rect.height / 2 * sin(t))
            }]
        case .rectangle(let rect):
            return [[CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.maxY),
                     CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.minY)]]
        case .path(let points):
            return points.count > 1 ? [points] : []
        }
    }

    /// What the mark covers on the page, for keeping new writing off it.
    var bounds: CGRect? {
        switch shape {
        case .text: return textRect
        case .highlight(let rect): return rect
        default:
            let points = polylines.flatMap { $0 }
            guard let first = points.first else { return nil }
            return points.dropFirst().reduce(CGRect(origin: first, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
                .insetBy(dx: -Self.lineWidth, dy: -Self.lineWidth)
        }
    }

    /// Draws the mark in page points; the caller scales the context to the page.
    func draw(in ctx: CGContext, onDark: Bool) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        switch shape {
        case .text:
            if let box = textBox, let rect = textRect { box.draw(in: ctx, rect: rect, onDark: onDark) }
        case .highlight(let rect):
            ctx.setFillColor(Self.wash.cgColor)
            ctx.fill(rect)
        default:
            ctx.setStrokeColor(Self.ink.cgColor)
            ctx.setLineWidth(Self.lineWidth)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            for line in polylines {
                ctx.addLines(between: line)
                ctx.strokePath()
            }
        }
    }

    /// The mark as the student's own ink, for keeping it. Text is kept as a text box instead.
    func strokes(at date: Date) -> [PKStroke] {
        if case .highlight(let rect) = shape {
            let y = rect.midY
            return [Self.stroke([CGPoint(x: rect.minX + rect.height / 2, y: y), CGPoint(x: rect.maxX - rect.height / 2, y: y)],
                                ink: PKInk(.marker, color: Self.wash.withAlphaComponent(0.5)), width: max(rect.height, 4), date: date)]
        }
        // PencilKit's pen draws thinner than its nominal width, so it gets more to match the line the student saw.
        return polylines.map { Self.stroke($0, ink: PKInk(.pen, color: Self.ink), width: Self.lineWidth * 1.6, date: date) }
    }

    /// The mark as a text box on the page, for keeping it.
    var item: PageItem? {
        guard let box = textBox, let rect = textRect else { return nil }
        return PageItem(content: .text(box), center: CGPoint(x: rect.midX, y: rect.midY), size: rect.size)
    }

    static func stroke(_ points: [CGPoint], ink: PKInk, width: CGFloat, date: Date) -> PKStroke {
        // PencilKit smooths between control points, so long straight runs get points along them to stay straight.
        var dense: [CGPoint] = []
        for (a, b) in zip(points, points.dropFirst()) {
            let steps = max(Int(hypot(b.x - a.x, b.y - a.y) / 6), 1)
            for step in 0..<steps {
                let t = CGFloat(step) / CGFloat(steps)
                dense.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
            }
        }
        if let last = points.last { dense.append(last) }
        let controls = dense.enumerated().map { index, point in
            PKStrokePoint(location: point, timeOffset: Double(index) * 0.01, size: CGSize(width: width, height: width),
                          opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }
        return PKStroke(ink: ink, path: PKStrokePath(controlPoints: controls, creationDate: date))
    }
}

/// What the tutor has drawn in the open notebook, page by page. Nothing here is saved until it is kept.
@MainActor
@Observable
final class AgentLayer {
    static let didChange = Notification.Name("AgentLayerDidChange")

    private(set) var marks: [UUID: [AgentMark]] = [:]
    /// Where the tutor is pointing, for a moment.
    private(set) var pointer: (pageID: UUID, point: CGPoint)?
    /// Counts every change, so a snapshot of the page knows when the marks on it are new.
    private(set) var revision = 0
    @ObservationIgnored private var nextID = 1
    @ObservationIgnored private var pointerFade: Task<Void, Never>?

    var count: Int { marks.values.reduce(0) { $0 + $1.count } }
    var isEmpty: Bool { count == 0 }

    func marks(on pageID: UUID) -> [AgentMark] { marks[pageID] ?? [] }

    @discardableResult
    func add(_ shape: AgentMark.Shape, on pageID: UUID) -> String {
        let id = "m\(nextID)"
        nextID += 1
        marks[pageID, default: []].append(AgentMark(id: id, shape: shape))
        changed()
        return id
    }

    @discardableResult
    func remove(_ id: String) -> Bool {
        for (pageID, list) in marks where list.contains(where: { $0.id == id }) {
            marks[pageID] = list.filter { $0.id != id }
            changed()
            return true
        }
        return false
    }

    /// The topmost mark under a point of a page, with a fingertip's margin.
    func mark(at point: CGPoint, on pageID: UUID, margin: CGFloat = 10) -> AgentMark? {
        marks(on: pageID).last { mark in
            guard let bounds = mark.bounds else { return false }
            return bounds.insetBy(dx: -margin, dy: -margin).contains(point)
        }
    }

    /// Moves a mark by an offset in page points, kept on the page.
    func move(_ id: String, by offset: CGSize, on pageID: UUID) {
        guard var list = marks[pageID], let index = list.firstIndex(where: { $0.id == id }), offset != .zero else { return }
        list[index].shape = list[index].shape.offset(by: offset)
        marks[pageID] = list
        changed()
    }

    func clear() {
        guard !marks.isEmpty || pointer != nil else { return }
        marks = [:]
        pointer = nil
        changed()
    }

    func point(at point: CGPoint, on pageID: UUID) {
        pointer = (pageID, point)
        changed()
        pointerFade?.cancel()
        pointerFade = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self else { return }
            self.pointer = nil
            self.changed()
        }
    }

    private func changed() {
        revision += 1
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }
}

/// Shows the tutor's marks over one page, above the ink. Touches go through to the page.
final class AgentMarksView: UIView {
    private var marks: [AgentMark] = []
    private var scale: CGFloat = 1
    private var onDark = false
    private let pulse = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        contentMode = .redraw
        pulse.fillColor = AgentMark.ink.withAlphaComponent(0.25).cgColor
        pulse.strokeColor = AgentMark.ink.cgColor
        pulse.lineWidth = 2
        layer.addSublayer(pulse)
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ marks: [AgentMark], pointer: CGPoint?, scale: CGFloat, onDark: Bool) {
        if marks != self.marks || scale != self.scale || onDark != self.onDark {
            self.marks = marks
            self.scale = scale
            self.onDark = onDark
            setNeedsDisplay()
        }
        showPointer(pointer.map { CGPoint(x: $0.x * scale, y: $0.y * scale) })
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext(), !marks.isEmpty else { return }
        ctx.scaleBy(x: scale, y: scale)
        for mark in marks { mark.draw(in: ctx, onDark: onDark) }
    }

    private func showPointer(_ point: CGPoint?) {
        guard let point else {
            pulse.removeAllAnimations()
            pulse.path = nil
            return
        }
        let radius: CGFloat = 14
        pulse.path = CGPath(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2), transform: nil)
        pulse.frame = bounds
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.6
        grow.toValue = 1.3
        grow.duration = 0.7
        grow.autoreverses = true
        grow.repeatCount = .infinity
        pulse.anchorPoint = CGPoint(x: point.x / max(bounds.width, 1), y: point.y / max(bounds.height, 1))
        pulse.frame = bounds
        pulse.add(grow, forKey: "pulse")
    }
}
