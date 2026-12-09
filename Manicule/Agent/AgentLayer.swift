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
        /// A drawing made of strokes and small labels, like a cube, a graph or a free-body diagram. It moves and is kept as one.
        case figure(strokes: [FigureStroke], labels: [FigureLabel])

        func offset(by d: CGSize) -> Shape {
            func moved(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x + d.width, y: p.y + d.height) }
            switch self {
            case .text(let string, let origin, let width, let size): return .text(string, origin: moved(origin), width: width, size: size)
            case .line(let from, let to, let arrow): return .line(from: moved(from), to: moved(to), arrow: arrow)
            case .ellipse(let rect): return .ellipse(rect.offsetBy(dx: d.width, dy: d.height))
            case .rectangle(let rect): return .rectangle(rect.offsetBy(dx: d.width, dy: d.height))
            case .highlight(let rect): return .highlight(rect.offsetBy(dx: d.width, dy: d.height))
            case .path(let points): return .path(points.map(moved))
            case .figure(let strokes, let labels):
                return .figure(strokes: strokes.map { FigureStroke(points: $0.points.map(moved), dashed: $0.dashed, arrow: $0.arrow) },
                               labels: labels.map { FigureLabel(text: $0.text, origin: moved($0.origin), width: $0.width, size: $0.size) })
            }
        }
    }

    /// One line of a figure: dashed for a hidden edge or a guide, with an arrowhead at its end for an axis or a force.
    struct FigureStroke: Hashable, Sendable {
        var points: [CGPoint]
        var dashed = false
        var arrow = false
    }

    /// A short label in a figure, like a vertex name or an axis, with TeX between dollar signs.
    struct FigureLabel: Hashable, Sendable {
        var text: String
        var origin: CGPoint
        var width: CGFloat
        var size: CGFloat

        var box: TextBox { AgentMark.box(text, size: size) }
        var rect: CGRect { CGRect(x: origin.x, y: origin.y, width: width, height: box.height(width: width)) }
    }

    let id: String
    var shape: Shape

    static let ink = UIColor(hex: 0xD2452F)
    static let wash = UIColor(hex: 0xF2C230, alpha: 0.35)
    /// The line width chosen in Settings › Assistant, read as the marks are drawn.
    static var lineWidth: CGFloat { TutorSettings.thickness.points }
    static let headLength: CGFloat = 14

    var textBox: TextBox? {
        guard case .text(let string, _, _, let size) = shape else { return nil }
        return Self.box(string, size: size)
    }

    /// The text's box on the page, its height following the words.
    var textRect: CGRect? {
        guard case .text(_, let origin, let width, _) = shape, let box = textBox else { return nil }
        return CGRect(x: origin.x, y: origin.y, width: width, height: box.height(width: width))
    }

    /// The two strokes of an arrowhead at `to`, coming from `from`.
    static func head(from: CGPoint, to: CGPoint, length: CGFloat = headLength) -> [CGPoint] {
        let angle = atan2(to.y - from.y, to.x - from.x)
        let wing = { (turn: CGFloat) in CGPoint(x: to.x - length * cos(angle + turn), y: to.y - length * sin(angle + turn)) }
        return [wing(.pi / 7), to, wing(-.pi / 7)]
    }

    /// Each solid line drawn, as points: an arrow is its shaft and the two strokes of its head.
    var polylines: [[CGPoint]] {
        switch shape {
        case .text, .highlight:
            return []
        case .line(let from, let to, let arrow):
            return arrow ? [[from, to], Self.head(from: from, to: to)] : [[from, to]]
        case .figure(let strokes, _):
            return strokes.flatMap { stroke -> [[CGPoint]] in
                guard stroke.points.count > 1 else { return [] }
                var lines = stroke.dashed ? Self.dashes(of: stroke.points) : [stroke.points]
                if stroke.arrow, let to = stroke.points.last {
                    lines.append(Self.head(from: stroke.points[stroke.points.count - 2], to: to, length: Self.headLength * 0.8))
                }
                return lines
            }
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

    /// A dashed line as its dashes, so it is drawn and kept as separate strokes. The pattern grows with the line, since
    /// round caps eat into the gaps: a thick line on a fixed pattern closed up into a solid one.
    static func dashes(of points: [CGPoint]) -> [[CGPoint]] {
        let dash = 2 * lineWidth + 2, gap = 2 * lineWidth + 3
        var result: [[CGPoint]] = []
        var current: [CGPoint] = []
        var drawing = true, left = dash
        if let first = points.first { current = [first] }
        for (a, b) in zip(points, points.dropFirst()) {
            var start = a
            var length = hypot(b.x - a.x, b.y - a.y)
            while length > 0 {
                let step = min(left, length)
                let t = step / max(hypot(b.x - start.x, b.y - start.y), .ulpOfOne)
                let end = CGPoint(x: start.x + (b.x - start.x) * t, y: start.y + (b.y - start.y) * t)
                if drawing { current.append(end) }
                left -= step
                length -= step
                start = end
                if left <= 0 {
                    if drawing, current.count > 1 { result.append(current) }
                    drawing.toggle()
                    left = drawing ? dash : gap
                    current = drawing ? [end] : []
                }
            }
        }
        if drawing, current.count > 1 { result.append(current) }
        return result
    }

    /// What the mark covers on the page, for keeping new writing off it.
    var bounds: CGRect? {
        switch shape {
        case .text: return textRect
        case .highlight(let rect): return rect
        default:
            var rects = polylines.flatMap { $0 }.map { CGRect(origin: $0, size: .zero) }
            if case .figure(_, let labels) = shape { rects += labels.map(\.rect) }
            guard let first = rects.first else { return nil }
            return rects.dropFirst().reduce(first) { $0.union($1) }.insetBy(dx: -Self.lineWidth, dy: -Self.lineWidth)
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
            if case .figure(_, let labels) = shape {
                for label in labels { label.box.draw(in: ctx, rect: label.rect, onDark: onDark) }
            }
        }
    }

    /// The mark as the student's own ink, for keeping it, in the colour chosen for kept marks. Text is kept as a text box instead. Each stroke is stamped a
    /// millisecond after the one before, from `date`, so each is known apart from the others.
    func strokes(at date: Date) -> [PKStroke] {
        if case .highlight(let rect) = shape {
            let y = rect.midY
            return [Self.stroke([CGPoint(x: rect.minX + rect.height / 2, y: y), CGPoint(x: rect.maxX - rect.height / 2, y: y)],
                                ink: PKInk(.marker, color: Self.wash.withAlphaComponent(0.5)), width: max(rect.height, 4), date: date)]
        }
        // Measured on screen, PencilKit's pen draws about 2 × its nominal width − 4 points (2.9 → 1.8, 4 → 4, 6.4 → 8.8,
        // 1.5 → nothing), so the nominal width that matches the line the student saw is half of it plus 2.
        let color = TutorSettings.keptColor.color(onDark: false)
        return polylines.enumerated().map { index, line in
            Self.stroke(line, ink: PKInk(.pen, color: color), width: Self.lineWidth / 2 + 2, date: date.addingTimeInterval(0.001 * Double(index)))
        }
    }

    /// The assistant's words as a text box, in red and the font chosen in Settings › Assistant.
    static func box(_ string: String, size: CGFloat, tint: TextBox.Tint = .tomato) -> TextBox {
        var box = TextBox(string: string, fontSize: size, tint: tint)
        box.face = TutorSettings.face
        return box
    }

    /// The mark's words as text boxes on the page, for keeping them: a text mark's own, or a figure's labels, in the
    /// colour chosen for kept marks.
    var items: [PageItem] {
        func kept(_ box: TextBox) -> TextBox {
            var box = box
            box.tint = TutorSettings.keptColor
            return box
        }
        if case .figure(_, let labels) = shape {
            return labels.map { PageItem(content: .text(kept($0.box)), center: CGPoint(x: $0.rect.midX, y: $0.rect.midY), size: $0.rect.size) }
        }
        guard let box = textBox, let rect = textRect else { return [] }
        return [PageItem(content: .text(kept(box)), center: CGPoint(x: rect.midX, y: rect.midY), size: rect.size)]
    }

    /// Whether keeping the mark adds ink, as every mark but plain text does.
    var hasInk: Bool {
        if case .text = shape { return false }
        return true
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
final class AgentLayer: SharesDocumentUndo {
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
            let before = marks
            marks[pageID] = list.filter { $0.id != id }
            changed()
            recordUndo(String(localized: "Erase Tutor's Mark"), before: before)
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

    /// Moves a mark by an offset in page points. Given the page's size, the mark stays on it: a swipe that starts on a mark
    /// once carried it off the page, out of sight, with no way to get it back.
    func move(_ id: String, by offset: CGSize, on pageID: UUID, within page: CGSize? = nil) {
        guard var list = marks[pageID], let index = list.firstIndex(where: { $0.id == id }), offset != .zero else { return }
        var offset = offset
        if let page, let bounds = list[index].bounds {
            offset.width = Self.clamped(offset.width, bounds.minX, bounds.width, page.width)
            offset.height = Self.clamped(offset.height, bounds.minY, bounds.height, page.height)
        }
        guard offset != .zero else { return }
        list[index].shape = list[index].shape.offset(by: offset)
        marks[pageID] = list
        changed()
    }

    /// An offset along one side that keeps a span starting at `start` on a page `side` long: wholly on it when it fits,
    /// else its start at the page's edge.
    nonisolated static func clamped(_ offset: CGFloat, _ start: CGFloat, _ length: CGFloat, _ side: CGFloat) -> CGFloat {
        let lowest = -start, highest = max(side - length - start, lowest)
        return min(max(offset, min(lowest, 0)), max(highest, 0))
    }

    /// Takes every mark away. With an action name it can be undone from the notebook's Undo, as Dismiss can.
    func clear(undoName: String? = nil) {
        guard !marks.isEmpty || pointer != nil else { return }
        let before = marks
        marks = [:]
        pointer = nil
        changed()
        if let undoName { recordUndo(undoName, before: before) }
    }

    // MARK: Undo

    /// The notebook's undo manager. The marks aren't part of the notebook, but moving, erasing or dismissing them is
    /// undone with everything else, so a stray swipe or tap never loses them.
    @ObservationIgnored weak var undoManager: UndoManager?

    /// Registers bringing the marks back to `before`, and redoing to how they are now.
    func recordUndo(_ name: String, before: [UUID: [AgentMark]]) {
        guard let undoManager, before != marks else { return }
        let after = marks
        undoManager.registerUndo(withTarget: self) { layer in
            layer.restore(before)
            layer.recordUndo(name, before: after)
        }
        undoManager.setActionName(name)
    }

    private func restore(_ saved: [UUID: [AgentMark]]) {
        marks = saved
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
