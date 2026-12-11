import UIKit
import PencilKit

/// A canvas bound to one page. Its undo manager is a proxy so PencilKit never writes to the document stack.
final class PageCanvasView: PKCanvasView {
    var pageID: UUID?
    /// True when this canvas covers the continuous page stack rather than a single page slot.
    var isStackCanvas = false
    var isLoaded = false
    weak var undoProxy: UndoManager?
    /// Counted lazily, only when an assistive technology asks, and reset whenever the drawing changes.
    var strokeCount: Int?
    /// Renders still to be looked over for a lost tile after ink was put on from the page's side.
    var tileChecks = 0
    /// A render found a tile of this canvas blank where ink runs, and it waits to be drawn again when the page is at rest.
    var awaitsRedraw = false
    private let holdGuard = LoneFingerHoldGuard()
    /// How many of PencilKit's handwriting holds wait for the guard, for tests.
    private(set) var guardedHolds = 0
    /// Holds PencilKit's taps back while a fingertip lands on a shape the page can pick up.
    let shapeTapGuard = ShapeTapGuard()
    private var guardedTaps = 0
    /// The highlighter's canvas, under this one: its ink is multiplied into a light page, so print shows through it.
    private(set) var ground: PageCanvasView?
    /// On the highlighter's canvas, the page's canvas it lies under.
    private(set) weak var sheet: PageCanvasView?
    /// PencilKit's own lasso is used on this canvas, so with it in hand all the ink is here.
    var lassoesItself = false
    private var lay = InkLay.apart
    private var drawsUnder = false
    /// Which of the page's strokes are the highlighter's, in the order the page keeps them.
    private var marks: [Bool] = []
    private var whole: PKDrawing?
    private var isLaying = false
    /// The canvas that is drawing ink a tool change moved to it. Until it has, the other goes on showing that ink.
    private weak var awaited: PageCanvasView?
    /// The highlights as flat shapes, under the highlighter's canvas, while they are kept even.
    private(set) var wash: HighlightWashView?
    /// Whether highlights keep one strength where they cross. The wash then shows the highlighter's ink and the ground
    /// holds it out of sight, in ink that draws nothing once it has been laid there; `ink` gives every stroke back as
    /// it was written.
    var evens = false {
        didSet { if evens != oldValue { turnEven() } }
    }
    /// `evens` was changed and the page is not yet shown the new way: turned on, the ground goes on showing the
    /// highlights until the wash has them worked out, and turned off, the wash does until the ground has drawn them.
    private var turning: Turning?
    /// Where on the page the eraser last was, while the wash mirrors it.
    private var rubbed: CGPoint?
    /// What the strokes the ground still draws itself cover of the page, and a little round them, in patches that
    /// don't touch one another, with how many strokes the ground held when that was so.
    private var covered: (count: Int, patches: [(box: CGRect, path: CGPath)])?
    /// The veil's shape for those patches at the ground's scale, kept from one stroke to the next.
    private var seen: (scale: CGFloat, path: CGMutablePath)?
    private let trail = TouchTrail()
    /// Strokes the page already holds reshaped while the canvas goes on showing them as drawn: by when each was drawn, with how many points.
    private var held: [Date: (points: Int, reshaped: PKStroke)] = [:]
    private var atRest: CanvasRest?
    /// How many rests the held strokes have waited for PencilKit to draw the ink as it landed.
    private var heldWaits = 0

    /// Where a page's ink lies: the highlighter's under and the rest over, or all of it on one of the two canvases.
    private enum InkLay { case apart, under, over }
    private enum Turning { case on, off }

    override var undoManager: UndoManager? { undoProxy ?? super.undoManager }

    override init(frame: CGRect) {
        super.init(frame: frame)
        addGestureRecognizer(holdGuard)
        addGestureRecognizer(shapeTapGuard)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        if guardedHolds == 0 { guardedHolds = holdGuard.guardHolds(in: self) }
        if guardedTaps == 0 { guardedTaps = shapeTapGuard.guardTaps(in: self) }
    }

    /// The stack scrolls, never the canvas. PencilKit turns the canvas's own pan back on after it drags a selection.
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        gestureRecognizer !== panGestureRecognizer && super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    // MARK: The highlighter's canvas

    /// This canvas and the one under it.
    var both: [PageCanvasView] { ground.map { [self, $0] } ?? [self] }
    /// The page's canvas, asked of either of the two.
    var owner: PageCanvasView { sheet ?? self }

    /// Lays the highlighter's canvas under this one. It goes wherever this one is put.
    func layGround() {
        guard ground == nil, sheet == nil else { return }
        let under = PageCanvasView(frame: frame)
        under.sheet = self
        under.isAccessibilityElement = false
        under.accessibilityElementsHidden = true
        under.drawingGestureRecognizer.addTarget(self, action: #selector(groundTouched))
        under.addGestureRecognizer(trail)
        ground = under
        _ = canvasRest
        tint(under)
        if let superview { superview.insertSubview(under, belowSubview: self) }
    }

    private func tint(_ under: PageCanvasView) {
        under.overrideUserInterfaceStyle = overrideUserInterfaceStyle
        under.layer.compositingFilter = overrideUserInterfaceStyle == .dark ? nil : "multiplyBlendMode"
        guard let wash, wash.onDark != (overrideUserInterfaceStyle == .dark) else { return }
        wash.onDark = overrideUserInterfaceStyle == .dark
        if hides { wash.show(ink.strokes) }
    }

    /// The lowest of the views that show this page's ink. What lies under the ink goes below it.
    var lowest: UIView { wash ?? ground ?? self }

    override var overrideUserInterfaceStyle: UIUserInterfaceStyle {
        didSet { if let ground { tint(ground) } }
    }

    override var drawingPolicy: PKCanvasViewDrawingPolicy {
        didSet { ground?.drawingPolicy = drawingPolicy }
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        guard let ground else { return }
        if let superview { superview.insertSubview(ground, belowSubview: self) } else { ground.removeFromSuperview() }
        guard let wash else { return }
        if let superview { superview.insertSubview(wash, belowSubview: ground) } else { wash.removeFromSuperview() }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        drawsUnder ? nil : super.hitTest(point, with: event)
    }

    /// Both canvases are the same window onto the page: `frame`, with the page `content` large and scrolled to `offset`.
    func place(frame: CGRect, content: CGSize, offset: CGPoint, scale: CGFloat) {
        for canvas in both {
            if canvas.zoomScale != scale || canvas.minimumZoomScale != scale || canvas.maximumZoomScale != scale {
                canvas.minimumZoomScale = min(canvas.minimumZoomScale, scale)
                canvas.maximumZoomScale = max(canvas.maximumZoomScale, scale)
                canvas.zoomScale = scale
                canvas.minimumZoomScale = scale
                canvas.maximumZoomScale = scale
            }
            if canvas.frame != frame { canvas.frame = frame }
            if canvas.contentSize != content { canvas.contentSize = content }
            if canvas.contentOffset != offset { canvas.contentOffset = offset }
        }
        wash?.place(frame: frame, offset: offset, scale: scale)
    }

    /// Takes the tool in hand. The highlighter draws on the canvas under this one and the eraser rubs there: at the
    /// highlighter's ink alone, or at all the ink, which is put there for it.
    func take(_ tool: PKTool, ruler: Bool, highlighterOnly: Bool) {
        let erases = tool is PKEraserTool
        let lay: InkLay = lassoesItself && tool is PKLassoTool ? .over : erases && !highlighterOnly ? .under : .apart
        drawsUnder = ground != nil && lay != .over && (erases || (tool as? PKInkingTool)?.inkType == .marker)
        for canvas in both { canvas.tool = tool }
        isRulerActive = ruler && !drawsUnder
        ground?.isRulerActive = ruler && drawsUnder
        guard lay != self.lay, ground != nil else { return }
        let ink = ink
        self.lay = lay
        put(ink, handingOver: true)
        veilAtRest()
    }

    var rulerIsOut: Bool { both.contains { $0.isRulerActive } }

    /// Whether a stroke is being drawn or rubbed out.
    var isInUse: Bool { both.contains { [.began, .changed].contains($0.drawingGestureRecognizer.state) } }

    /// All the page's ink, from both canvases, in the order the page keeps it.
    var ink: PKDrawing {
        get {
            guard let ground else { return withHeld(drawing) }
            if let whole { return whole }
            var merged = lay == .under ? UnseenInk.shown(ground.drawing) : drawing
            let under = lay == .apart ? UnseenInk.shown(ground.drawing).strokes : []
            if !under.isEmpty {
                let over = drawing.strokes
                var strokes: [PKStroke] = []
                var u = 0, o = 0
                for mark in marks {
                    if mark, u < under.count {
                        strokes.append(under[u])
                        u += 1
                    } else if !mark, o < over.count {
                        strokes.append(over[o])
                        o += 1
                    }
                }
                merged = over.isEmpty ? UnseenInk.shown(ground.drawing) : PKDrawing(strokes: strokes + over[o...] + under[u...])
            }
            marks = merged.strokes.map { $0.ink.inkType == .marker }
            merged = withHeld(merged)
            whole = merged
            return merged
        }
        set { put(newValue, handingOver: false) }
    }

    // MARK: Strokes held reshaped

    /// Tells when this page's two canvases can be given a drawing. A touch on either counts if it could draw: with Pencil-only drawing a finger scrolls and a palm rests.
    var canvasRest: CanvasRest {
        let rest = atRest ?? CanvasRest()
        atRest = rest
        for canvas in both { rest.watch(canvas) { [weak self] touch in self?.drawingPolicy != .pencilOnly || touch.type == .pencil } }
        return rest
    }

    /// Whether the canvas still shows as drawn a stroke the page holds reshaped.
    var isHolding: Bool { !held.isEmpty }

    /// The page holds `reshaped` in place of `drawn`, which the canvas goes on showing until `showHeld`.
    func hold(_ reshaped: PKStroke, for drawn: PKStroke) {
        held[drawn.path.creationDate] = (drawn.path.count, reshaped)
        whole = nil
    }

    /// The reshaped stroke the page holds in place of one on a canvas, if that one is still whole as it was drawn.
    private func reshaped(for stroke: PKStroke) -> PKStroke? {
        guard let waiting = held[stroke.path.creationDate], stroke.mask == nil, stroke.path.count == waiting.points,
              stroke.transform == waiting.reshaped.transform else { return nil }
        return waiting.reshaped
    }

    /// `laid` as the page holds it, with each stroke that is held reshaped in place of the one drawn. One no canvas has whole any more is forgotten.
    private func withHeld(_ laid: PKDrawing) -> PKDrawing {
        guard !held.isEmpty else { return laid }
        var found: Set<Date> = []
        let strokes = laid.strokes.map { stroke -> PKStroke in
            guard let reshaped = reshaped(for: stroke) else { return stroke }
            found.insert(stroke.path.creationDate)
            return reshaped
        }
        if found.count != held.count { held = held.filter { found.contains($0.key) } }
        return found.isEmpty ? laid : PKDrawing(strokes: strokes)
    }

    /// Whether the canvases can be given the strokes held reshaped: PencilKit has drawn every tile ink runs through, or has had twenty rests to. Given a drawing before it has drawn a stroke that just landed, a canvas shows nothing of that stroke for a moment.
    func isReadyToShowHeld() -> Bool {
        guard heldWaits < 20, both.contains(where: \.hasBlankInkTile) else { return true }
        heldWaits += 1
        return false
    }

    /// Gives the canvases the reshaped strokes in place of the ones drawn, and returns those it gave a drawing: only a canvas that has one, and its own drawing with those strokes changed.
    @discardableResult
    func showHeld() -> [PageCanvasView] {
        guard !held.isEmpty else { return [] }
        heldWaits = 0
        var shown: [PageCanvasView] = []
        isLaying = true
        for canvas in both {
            var drawing = canvas.drawing
            let strokes = drawing.strokes
            guard strokes.contains(where: { reshaped(for: $0) != nil }) else { continue }
            drawing.strokes = strokes.map { reshaped(for: $0).map(Self.redrawn) ?? $0 }
            canvas.drawing = drawing
            shown.append(canvas)
        }
        isLaying = false
        held.removeAll()
        whole = nil
        return shown
    }

    /// PencilKit keeps the picture of a stroke it knows, and one given back only moved, turned or resized, as an undo
    /// of a move gives it, keeps showing where it was. Each stroke the canvas shows elsewhere goes on as a new one.
    static func renewingMoved(_ laid: PKDrawing, shown: PKDrawing) -> PKDrawing {
        let showing = shown.strokes, strokes = laid.strokes
        guard !showing.isEmpty, !strokes.isEmpty else { return laid }
        var known: [Date: [PKStroke]] = [:]
        for stroke in showing { known[stroke.path.creationDate, default: []].append(stroke) }
        var renewed = false
        let laidOut = strokes.map { stroke -> PKStroke in
            guard let same = known[stroke.path.creationDate], !same.contains(where: { liesAlike($0, stroke) }) else { return stroke }
            renewed = true
            return PKStroke(ink: stroke.ink, path: stroke.path, transform: stroke.transform, mask: stroke.mask, randomSeed: stroke.randomSeed)
        }
        return renewed ? PKDrawing(strokes: laidOut) : laid
    }

    /// Whether two strokes drawn at one moment lie in the same place on the page.
    private static func liesAlike(_ one: PKStroke, _ other: PKStroke) -> Bool {
        let a = one.path, b = other.path
        return one.transform == other.transform && a.count == b.count && a.first?.location == b.first?.location
            && a.last?.location == b.last?.location && (one.mask == nil) == (other.mask == nil)
    }

    /// From iOS 27 PencilKit is known to draw again a stroke it knows once its path has changed. Before, the canvas is given a new stroke to be sure.
    private static func redrawn(_ stroke: PKStroke) -> PKStroke {
        if #available(iOS 27.0, *) { return stroke }
        return PKStroke(ink: stroke.ink, path: stroke.path, transform: stroke.transform, mask: stroke.mask, randomSeed: stroke.randomSeed)
    }

    /// Ink a tool change moves from one canvas to the other is taken off the first only once the second has drawn
    /// it, so it never blinks.
    private func put(_ ink: PKDrawing, handingOver: Bool) {
        held.removeAll()
        heldWaits = 0
        // Nothing waits to be shown any more, but a canvas that lost a tile still waits for its rest; an emptied one has nothing to draw again.
        if ink.strokes.isEmpty { for canvas in both { canvas.awaitsRedraw = false } }
        if !both.contains(where: \.awaitsRedraw) { atRest?.cancel() }
        guard let ground else { return drawing = Self.renewingMoved(ink, shown: drawing) }
        let strokes = ink.strokes
        marks = strokes.map { $0.ink.inkType == .marker }
        var under = PKDrawing(), over = PKDrawing()
        switch lay {
        case .under: under = ink
        case .over: over = ink
        case .apart where !marks.contains(true): over = ink
        case .apart where !marks.contains(false): under = ink
        case .apart:
            under = PKDrawing(strokes: zip(strokes, marks).filter { $0.1 }.map(\.0))
            over = PKDrawing(strokes: zip(strokes, marks).filter { !$0.1 }.map(\.0))
        }
        if hides, marks.contains(true) { under = PKDrawing(strokes: under.strokes.map(UnseenInk.hidden)) }
        // PencilKit keeps the picture of a stroke it knows, so a ground that still draws a highlight itself is emptied first.
        let afresh = hides && ground.drawing.strokes.contains(where: draws)
        covered = hides ? (count: under.strokes.count, patches: []) : nil
        seen = nil
        awaited = nil
        isLaying = true
        for (canvas, laid) in [(ground, under), (self, over)] where canvas.drawing != laid {
            if handingOver, laid.strokes.count < canvas.drawing.strokes.count { continue }
            if afresh, canvas === ground { canvas.drawing = PKDrawing() }
            canvas.drawing = Self.renewingMoved(laid, shown: canvas.drawing)
            if handingOver { awaited = canvas }
        }
        isLaying = false
        whole = ink
        if !handingOver || awaited == nil {
            CATransaction.withoutActions {
                layWash(strokes)
                veilAtRest()
            }
        }
        guard handingOver else { return }
        guard let awaited else { return settle() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self, weak awaited] in
            if let awaited { self?.didFinishRendering(awaited) }
        }
    }

    /// Takes off each canvas the ink that has been handed to the other.
    private func settle() {
        awaited = nil
        guard let ground else { return }
        isLaying = true
        for canvas in both {
            let strokes = canvas.drawing.strokes
            let kept = strokes.filter { lay == .apart ? ($0.ink.inkType == .marker) == (canvas === ground) : (lay == .under) == (canvas === ground) }
            if kept.count != strokes.count { canvas.drawing = PKDrawing(strokes: kept) }
        }
        isLaying = false
        CATransaction.withoutActions {
            layWash(ink.strokes)
            veilAtRest()
        }
    }

    func didFinishRendering(_ canvas: PageCanvasView) {
        if awaited === canvas { settle() }
        if turning == .off, canvas === ground { finishTurningOff() }
    }

    /// The ink on one of the two canvases changed. Returns whether PencilKit changed it, and not this canvas laying it.
    func inkDidChange() -> Bool {
        guard !isLaying else { return false }
        if awaited != nil { settle() }
        whole = nil
        if hides { land() }
        return true
    }

    // MARK: Even highlights

    /// Whether the highlighter's strokes on the ground are in unseen ink. PencilKit's own lasso needs them as they are.
    private var hides: Bool { evens && turning != .on && lay != .over && ground != nil }

    private func layWash(_ strokes: [PKStroke]) {
        guard hides else {
            if turning == nil { clearWash() }
            return
        }
        guard let wash = wash ?? makeWash() else { return }
        wash.isHidden = false
        wash.show(strokes)
    }

    private func makeWash() -> HighlightWashView? {
        guard let ground else { return nil }
        let made = HighlightWashView(frame: ground.frame)
        made.onDark = overrideUserInterfaceStyle == .dark
        made.place(frame: ground.frame, offset: ground.contentOffset, scale: ground.zoomScale)
        ground.superview?.insertSubview(made, belowSubview: ground)
        wash = made
        return made
    }

    private func clearWash() {
        wash?.show([])
        wash?.isHidden = true
    }

    /// Whether the ground draws a highlighter stroke itself: one the highlighter has drawn since ink was last laid.
    private func draws(_ stroke: PKStroke) -> Bool {
        stroke.ink.inkType == .marker && !UnseenInk.isUnseen(stroke) && stroke.ink.color.cgColor.alpha > 0
    }

    /// At rest the ground shows nothing of its own while the wash shows the highlights, whatever PencilKit has in its
    /// tiles. Ink moved to it by a tool change is seen once it has drawn it.
    private func veilAtRest() {
        guard let ground else { return }
        let veiled = turning == .off || (hides && (lay == .apart ? awaited == nil : awaited === ground))
        if !veiled {
            ground.layer.mask = nil
        } else if ground.layer.mask == nil || ground.layer.mask is CAShapeLayer {
            ground.layer.mask = CALayer()
        }
    }

    /// While the highlighter draws, the ground is seen, all but where it still draws earlier strokes itself: those the
    /// wash shows. Laying the ground afresh after each stroke instead costs the next stroke if it comes quickly.
    func unveil() {
        guard let ground, let veil = ground.layer.mask, !(veil is CAShapeLayer) else { return }
        let strokes = ground.drawing.strokes, scale = ground.zoomScale
        if covered?.count != strokes.count {
            covered = (count: strokes.count, patches: [])
            seen = nil
            for stroke in strokes where draws(stroke) { cover(stroke) }
        }
        guard let patches = covered?.patches, !patches.isEmpty else { return ground.layer.mask = nil }
        if seen?.scale != scale {
            let path = CGMutablePath(), toCanvas = CGAffineTransform(scaleX: scale, y: scale)
            path.addRect(CGRect(origin: .zero, size: ground.contentSize).insetBy(dx: -4096, dy: -4096))
            for patch in patches { path.addPath(patch.path, transform: toCanvas) }
            seen = (scale, path)
        }
        let mask = CAShapeLayer()
        mask.path = seen?.path
        mask.fillRule = .evenOdd
        ground.layer.mask = mask
    }

    /// Adds a stroke the ground draws itself to what is covered: its mark's outline and two points round it, where
    /// PencilKit's softer edge of the same stroke falls. It is joined only to the patches it touches, so a long run
    /// of highlights costs little more a stroke at its end than at its start.
    private func cover(_ stroke: PKStroke) {
        guard let outline = wash?.outline(of: stroke) else { return }
        var path = outline.union(outline.copy(strokingWithWidth: 4, lineCap: .round, lineJoin: .round, miterLimit: 2))
        var box = path.boundingBoxOfPath, apart: [(box: CGRect, path: CGPath)] = []
        for patch in covered?.patches ?? [] {
            if patch.box.intersects(box), patch.path.intersects(path) {
                path = path.union(patch.path)
                box = box.union(patch.box)
            } else {
                apart.append(patch)
            }
        }
        if apart.count == covered?.patches.count, let scale = seen?.scale {
            seen?.path.addPath(path, transform: CGAffineTransform(scaleX: scale, y: scale))
        } else {
            seen = nil
        }
        covered?.patches = apart + [(box, path)]
    }

    /// PencilKit keeps the picture of a stroke it knows, so the ground is emptied before it is given strokes whose
    /// ink went from seen to unseen, or back.
    private func layAfresh(_ strokes: [PKStroke]) {
        guard let ground else { return }
        isLaying = true
        ground.drawing = PKDrawing()
        ground.drawing = PKDrawing(strokes: strokes)
        isLaying = false
    }

    /// PencilKit changed the ground: the highlighter's stroke landed, or an eraser lifted. The wash takes the stroke
    /// in the same frame as the ground stops being seen. The ground keeps it in its own ink until ink is next laid.
    private func land() {
        guard let ground else { return }
        rubbed = nil
        let strokes = ground.drawing.strokes
        // One stroke more, and the highlighter's: the rest of the page is not gone through again.
        let one = lay == .apart && ground.tool is PKInkingTool && covered?.count == strokes.count - 1 && wash?.isWorking == false
        let drawn = one ? strokes.last.flatMap { draws($0) ? $0 : nil } : nil
        // In one transaction, or a frame could show the stroke twice.
        CATransaction.withoutActions {
            if let drawn, let wash { wash.add(drawn) } else { layWash(ink.strokes) }
            veilAtRest()
        }
        if let drawn {
            cover(drawn)
            covered?.count = strokes.count
        } else if lay == .under, strokes.contains(where: draws) {
            // The ground is in sight with an eraser in hand, so a highlight it has been given back is hidden at once.
            layAfresh(strokes.map { draws($0) ? UnseenInk.hidden($0) : $0 })
            covered = (count: strokes.count, patches: [])
            seen = nil
        } else {
            covered = nil
            seen = nil
        }
    }

    private func turnEven() {
        guard let ground else { return }
        turning = nil
        let ink = ink
        guard ground.drawing.strokes.contains(where: { $0.ink.inkType == .marker }) else { return put(ink, handingOver: false) }
        if evens {
            turning = .on
            guard let wash = wash ?? makeWash() else { return finishTurningOn() }
            wash.isHidden = true
            wash.show(ink.strokes) { [weak self] in self?.finishTurningOn() }
        } else {
            turning = .off
            put(ink, handingOver: false)
            layAfresh(ground.drawing.strokes)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.finishTurningOff() }
        }
    }

    private func finishTurningOn() {
        guard turning == .on, let ground else { return }
        turning = nil
        put(ink, handingOver: false)
        layAfresh(ground.drawing.strokes)
    }

    private func finishTurningOff() {
        guard turning == .off else { return }
        turning = nil
        CATransaction.withoutActions {
            if !hides { clearWash() }
            veilAtRest()
        }
    }

    /// The highlighter draws on the ground in sight, and an eraser's way over it is mirrored on the wash.
    @objc private func groundTouched(_ recognizer: UIGestureRecognizer) {
        guard let ground, hides else { return }
        let at = recognizer.location(in: ground), scale = max(ground.zoomScale, 0.01)
        let point = CGPoint(x: at.x / scale, y: at.y / scale)
        let eraser = ground.tool as? PKEraserTool
        switch recognizer.state {
        case .began, .changed:
            if eraser == nil { unveil() }
            guard let eraser else { break }
            // The touch's way since it landed: this recogniser begins some way into a rub.
            var way = trail.take(near: at).map { CGPoint(x: $0.x / scale, y: $0.y / scale) }
            if way.isEmpty { way = [point] }
            var from = rubbed ?? way[0]
            for next in way {
                wash?.rub(from: from, to: next, width: eraser.eraserType == .vector ? nil : eraser.width / scale)
                from = next
            }
            rubbed = from
        case .ended:
            // PencilKit says what changed in a moment. If nothing did, the wash goes back to what is on the page.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.rest() }
        default:
            rest()
        }
    }

    /// Nothing is being drawn or rubbed out: the wash shows what the page holds, and the ground nothing.
    private func rest() {
        guard let ground, ground.drawingGestureRecognizer.state == .possible else { return }
        CATransaction.withoutActions {
            if rubbed != nil, hides { layWash(ink.strokes) }
            veilAtRest()
        }
        rubbed = nil
    }

    /// PencilKit draws its tiles again only when the strokes change, so the canvas is emptied and given them back.
    func redrawTiles() {
        let strokes = drawing.strokes
        owner.isLaying = true
        drawing = PKDrawing()
        drawing = PKDrawing(strokes: strokes)
        owner.isLaying = false
    }

    /// Whether a tile in the canvas's window is empty where a stroke runs through it: PencilKit can lose a tile's render when memory runs short and leave it blank until the strokes change. Tiles left outside the window keep no picture and don't count.
    var hasBlankInkTile: Bool {
        let shown = bounds
        let blank = tileLayers(in: self).filter { $0.contents == nil && !$0.isHidden }.map { $0.convert($0.bounds, to: layer).intersection(shown) }.filter { !$0.isEmpty }
        let scale = zoomScale, ink = drawing
        guard !blank.isEmpty, blank.contains(where: { $0.intersects(ink.bounds.scaled(by: scale)) }) else { return false }
        for stroke in ink.strokes where !UnseenInk.isUnseen(stroke) {
            let near = blank.filter { $0.intersects(stroke.renderBounds.scaled(by: scale)) }
            guard !near.isEmpty else { continue }
            for point in stroke.path.interpolatedPoints(by: .distance(4)) {
                let location = point.location.applying(stroke.transform)
                if near.contains(where: { $0.contains(CGPoint(x: location.x * scale, y: location.y * scale)) }) { return true }
            }
        }
        return false
    }

    private func tileLayers(in view: UIView) -> [CALayer] {
        guard NSStringFromClass(type(of: view)) == "PKCanvasAttachmentView" else { return view.subviews.flatMap { tileLayers(in: $0) } }
        return view.subviews.flatMap { holder in (holder.layer.sublayers ?? []).filter { $0.delegate == nil } }
    }

    /// The page's own actions for assistive technologies, such as turning it in single flow.
    var pageActions: [UIAccessibilityCustomAction]?
    /// Asked each time the actions are read: pasting the clipboard's ink or picture, while there is one.
    var pasteAction: (() -> UIAccessibilityCustomAction?)?

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            let all = (pageActions ?? []) + [pasteAction?()].compactMap { $0 }
            return all.isEmpty ? nil : all
        }
        set { pageActions = newValue }
    }

    override var accessibilityValue: String? {
        get {
            let count = strokeCount ?? ink.strokes.count
            strokeCount = count
            return count == 0 ? String(localized: "canvas.empty", defaultValue: "Empty") : String(localized: "\(count) strokes")
        }
        set {}
    }
}

/// The page stack's scroll view. It leaves a drag to something else when asked, as when a finger lands on selected
/// ink, and holds its zoom while a handle is shaping that ink.
final class PageScrollView: UIScrollView {
    var yieldsDrag: ((UIPanGestureRecognizer) -> Bool)?
    var holdsZoom: (() -> Bool)?

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGestureRecognizer, yieldsDrag?(panGestureRecognizer) == true { return false }
        if gestureRecognizer === pinchGestureRecognizer, holdsZoom?() == true { return false }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}

/// Stays first responder so the page stack's key commands work on every page, and routes ⌘Z to the document.
final class ResponderAnchor: UIView {
    weak var undoProxy: UndoManager?
    var onResign: (() -> Void)?
    override var canBecomeFirstResponder: Bool { true }
    override var undoManager: UndoManager? { undoProxy ?? super.undoManager }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { onResign?() }
        return resigned
    }
}

/// Marks where the words being looked for are on a page. The match being shown is outlined as well as filled,
/// so it never stands out by colour alone. Each mark is its own small layer: a page zoomed to 5× is too large to draw whole.
final class FindHighlightView: UIView {
    private var marks: [CAShapeLayer] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ rects: [CGRect], current: CGRect?, scale: CGFloat, onDark: Bool) {
        while marks.count > rects.count { marks.removeLast().removeFromSuperlayer() }
        while marks.count < rects.count {
            let mark = CAShapeLayer()
            layer.addSublayer(mark)
            marks.append(mark)
        }
        CATransaction.withoutActions {
            for (mark, rect) in zip(marks, rects) {
                let box = rect.scaled(by: scale).insetBy(dx: -3, dy: -2)
                let shown = rect == current
                mark.path = CGPath(roundedRect: box, cornerWidth: 3, cornerHeight: 3, transform: nil)
                mark.fillColor = UIColor(hex: 0xE8B023, alpha: shown ? 0.5 : 0.3).cgColor
                mark.strokeColor = shown ? UIColor(hex: onDark ? 0xF7F1E3 : 0x1B2230).cgColor : UIColor(hex: 0xB07F0E).cgColor
                mark.lineWidth = shown ? 2 : 1
            }
        }
    }
}

/// A whiteboard among the pages: what is on it, on a card that opens it. Nothing is written here.
final class BoardCardView: UIView {
    private let picture = UIImageView()
    private let chip = UIView()
    private let label = UILabel()
    private let symbol = UIImageView(image: UIImage(systemName: "arrow.up.left.and.arrow.down.right",
                                                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)))
    var onOpen: (() -> Void)?
    /// What the picture was drawn from, so it is only drawn again when that changes.
    var shownKey: String?

    var image: UIImage? {
        get { picture.image }
        set { picture.image = newValue }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        picture.contentMode = .scaleAspectFill
        picture.clipsToBounds = true
        picture.frame = bounds
        picture.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(picture)

        chip.backgroundColor = .board
        chip.layer.borderColor = UIColor.hairline.resolvedColor(with: traitCollection).cgColor
        chip.layer.borderWidth = 1
        chip.layer.shadowColor = UIColor(hex: 0x3A2A12).cgColor
        chip.layer.shadowOpacity = 0.16
        chip.layer.shadowRadius = 3
        chip.layer.shadowOffset = CGSize(width: 0, height: 1)
        chip.isUserInteractionEnabled = false
        label.text = String(localized: "Open Whiteboard")
        let style = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .subheadline)
        label.font = UIFont(descriptor: style.withSymbolicTraits(.traitBold) ?? style, size: 0)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
        label.textAlignment = .center
        label.textColor = .ink
        symbol.tintColor = .ink
        let row = UIStackView(arrangedSubviews: [symbol, label])
        row.spacing = Space.x2
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        chip.translatesAutoresizingMaskIntoConstraints = false
        chip.addSubview(row)
        addSubview(chip)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: chip.leadingAnchor, constant: Space.x4),
            row.trailingAnchor.constraint(equalTo: chip.trailingAnchor, constant: -Space.x4),
            row.topAnchor.constraint(equalTo: chip.topAnchor, constant: Space.x2),
            row.bottomAnchor.constraint(equalTo: chip.bottomAnchor, constant: -Space.x2),
            chip.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            chip.centerXAnchor.constraint(equalTo: centerXAnchor),
            chip.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Space.x5),
            chip.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -Space.x4),
        ])
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(open)))
        addInteraction(UIPointerInteraction())
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityHint = String(localized: "Opens the whiteboard")
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (self: Self, _) in
            self.chip.layer.borderColor = UIColor.hairline.resolvedColor(with: self.traitCollection).cgColor
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        chip.layer.cornerRadius = Radius.plate
    }

    @objc private func open() { onOpen?() }

    override func accessibilityActivate() -> Bool {
        onOpen?()
        return true
    }
}

/// A transparent container that passes bare-area touches through to views underneath.
final class PassThroughContainerView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = false
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

/// Paired over-ink overlay for a `PageSlotView` in continuous stack mode.
///
/// Sits above `StackInkView` with the exact same `frame` as its `PageSlotView`, so study tape, whiteboard cards,
/// item selection handles, picture cropping, text editing, find highlights, and tutor marks stay in page-local
/// coordinates while rendering and receiving touches above handwriting.
final class PageOverlaySlotView: UIView {
    weak var slot: PageSlotView?
    /// Dims non-current pages while presenting, covering both the paper and the stack ink over this page.
    private var dimVeil: UIView?

    init(slot: PageSlotView) {
        self.slot = slot
        super.init(frame: slot.frame)
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = true
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Shows or hides a translucent desk veil over this page while presenting another page.
    func setDimmed(_ dimmed: Bool) {
        guard dimmed != (dimVeil != nil) else { return }
        if dimmed {
            let veil = UIView(frame: bounds)
            veil.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            veil.backgroundColor = UIColor.desk.withAlphaComponent(0.75)
            veil.isUserInteractionEnabled = false
            veil.isAccessibilityElement = false
            addSubview(veil)
            dimVeil = veil
        } else {
            dimVeil?.removeFromSuperview()
            dimVeil = nil
        }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01 else { return nil }
        if let hit = super.hitTest(point, with: event), hit !== self, hit !== dimVeil { return hit }
        guard !clipsToBounds else { return nil }
        for view in subviews.reversed() where view is ItemSelectionView || view is ItemCropView {
            if let hit = view.hitTest(convert(point, to: view), with: event) { return hit }
        }
        return nil
    }
}

/// Per-page handwriting accessibility proxy used in continuous stack mode, where multiple pages share one canvas.
final class PageInkAccessibilityView: UIView {
    var pageID: UUID
    var pageActions: [UIAccessibilityCustomAction]?
    var pasteAction: (() -> UIAccessibilityCustomAction?)?
    var strokeCountProvider: (() -> Int)?

    init(pageID: UUID, frame: CGRect) {
        self.pageID = pageID
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        isAccessibilityElement = true
        accessibilityTraits = .allowsDirectInteraction
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }

    required init?(coder: NSCoder) { fatalError() }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            let all = (pageActions ?? []) + [pasteAction?()].compactMap { $0 }
            return all.isEmpty ? nil : all
        }
        set { pageActions = newValue }
    }

    override var accessibilityValue: String? {
        get {
            let count = strokeCountProvider?() ?? 0
            return count == 0 ? String(localized: "canvas.empty", defaultValue: "Empty") : String(localized: "\(count) strokes")
        }
        set {}
    }
}

/// `contentView` for the page stack. In continuous stack mode (`stackInkView != nil`), routes touches in the ink
/// layer through `stackInkView` while keeping `PageCanvasView`s (and their `ground`/`wash` subviews) as direct
/// subviews of `contentView` so `multiplyBlendMode` composites directly against the `PageSlotView`s underneath.
final class StackContentView: UIView {
    weak var stackInk: StackInkCoordinator?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01 else { return nil }
        var testedStackInk = false
        for subview in subviews.reversed() {
            if let canvas = subview as? PageCanvasView, let stackInk, stackInk.owns(canvas) {
                if !testedStackInk {
                    testedStackInk = true
                    if let hit = stackInk.hitTest(point, in: self, with: event) { return hit }
                }
                continue
            }
            if let hit = subview.hitTest(convert(point, to: subview), with: event) {
                return hit
            }
        }
        return nil
    }
}

/// Manages the continuous stack's handwriting canvas(es), attaching them (with their `ground` and `wash`) directly
/// to `contentView` so CoreAnimation's `multiplyBlendMode` blends highlights directly into the `PageSlotView`s beneath.
@MainActor
final class StackInkCoordinator {
    private(set) var lightCanvas: PageCanvasView?
    private(set) var darkCanvas: PageCanvasView?
    var lightProjection = StackInkProjection()
    var darkProjection = StackInkProjection()
    /// Pages whose ink has loaded from disk and been projected into their appearance canvas.
    var loadedPages: Set<UUID> = []
    var isEnabled = false

    weak var hostView: UIView?
    weak var overInkContainer: UIView?

    /// Maps a point in `contentView` coordinates to the laid-out non-board page under it and its ink appearance.
    var targetAtPoint: ((CGPoint) -> (pageID: UUID, appearance: UIUserInterfaceStyle)?)?
    /// Returns true when the point falls on a whiteboard card (touches should fall through to open the card).
    var isOnBoardCard: ((CGPoint) -> Bool)?
    /// Returns true while an eraser tool is active, enabling smart routing onto overhanging opposite-appearance tails.
    var isErasing: (() -> Bool)?

    var activeCanvases: [PageCanvasView] { [lightCanvas, darkCanvas].compactMap { $0 } }

    /// The lowest view belonging to the stack ink layer (`wash`, `ground`, or `canvas`), used to keep slots below ink.
    var lowestInkView: UIView? {
        guard let hostView else { return nil }
        let lows = Set(activeCanvases.map { ObjectIdentifier($0.lowest) })
        return hostView.subviews.first { lows.contains(ObjectIdentifier($0)) }
    }

    func owns(_ canvas: PageCanvasView) -> Bool {
        let owner = canvas.owner
        return owner === lightCanvas || owner === darkCanvas
    }

    func canvas(for appearance: UIUserInterfaceStyle) -> PageCanvasView? {
        appearance == .dark ? darkCanvas : lightCanvas
    }

    func appearance(of canvas: PageCanvasView) -> UIUserInterfaceStyle? {
        let owner = canvas.owner
        if owner === lightCanvas { return .light }
        if owner === darkCanvas { return .dark }
        return nil
    }

    func setCanvas(_ canvas: PageCanvasView?, for appearance: UIUserInterfaceStyle) {
        let previous = self.canvas(for: appearance)
        if previous === canvas { return }
        previous?.removeFromSuperview()
        if appearance == .dark {
            darkCanvas = canvas
            if canvas == nil { darkProjection = StackInkProjection() }
        } else {
            lightCanvas = canvas
            if canvas == nil { lightProjection = StackInkProjection() }
        }
        if let canvas {
            canvas.isStackCanvas = true
            canvas.pageID = nil
            canvas.isAccessibilityElement = false
            canvas.accessibilityElementsHidden = true
            canvas.overrideUserInterfaceStyle = appearance
            if let hostView {
                if let overInkContainer, overInkContainer.superview === hostView {
                    hostView.insertSubview(canvas, belowSubview: overInkContainer)
                } else {
                    hostView.addSubview(canvas)
                }
            }
        }
    }

    func withProjection<T>(for canvas: PageCanvasView, _ body: (inout StackInkProjection) -> T) -> T? {
        let owner = canvas.owner
        if owner === lightCanvas { return body(&lightProjection) }
        if owner === darkCanvas { return body(&darkProjection) }
        return nil
    }

    func projection(for canvas: PageCanvasView) -> StackInkProjection? {
        let owner = canvas.owner
        if owner === lightCanvas { return lightProjection }
        if owner === darkCanvas { return darkProjection }
        return nil
    }

    func projection(for appearance: UIUserInterfaceStyle) -> StackInkProjection {
        appearance == .dark ? darkProjection : lightProjection
    }

    func canvas(containingPage id: UUID) -> PageCanvasView? {
        if let lightCanvas, lightProjection.pageFrames[id] != nil { return lightCanvas }
        if let darkCanvas, darkProjection.pageFrames[id] != nil { return darkCanvas }
        return nil
    }

    func hitTest(_ point: CGPoint, in container: UIView, with event: UIEvent?) -> UIView? {
        guard isEnabled else { return nil }
        if isOnBoardCard?(point) == true { return nil }
        let target = targetAtPoint?(point)
        if let target, !loadedPages.contains(target.pageID) { return nil }

        let primary: PageCanvasView?
        let opposite: PageCanvasView?
        if let target {
            primary = canvas(for: target.appearance)
            opposite = canvas(for: target.appearance == .dark ? .light : .dark)
        } else {
            primary = lightCanvas ?? darkCanvas
            opposite = primary === lightCanvas ? darkCanvas : lightCanvas
        }

        var chosen = primary ?? opposite
        // Mixed light/dark seam: when erasing on a page with no local stroke under the tip, route to an overhanging opposite-appearance stroke.
        if isErasing?() == true, let primary, let opposite,
           !hasStroke(near: point, in: primary, from: container), hasStroke(near: point, in: opposite, from: container) {
            chosen = opposite
        }
        guard let chosen else { return nil }
        if let hit = chosen.hitTest(container.convert(point, to: chosen), with: event) { return hit }
        if let ground = chosen.ground, let hit = ground.hitTest(container.convert(point, to: ground), with: event) { return hit }
        return nil
    }

    private func hasStroke(near pointInContainer: CGPoint, in canvas: PageCanvasView, from container: UIView) -> Bool {
        let scale = max(canvas.zoomScale, 0.01)
        let inCanvas = container.convert(pointInContainer, to: canvas)
        let canvasPoint = CGPoint(x: inCanvas.x / scale, y: inCanvas.y / scale)
        let margin = 24 / scale
        let probe = CGRect(x: canvasPoint.x - margin, y: canvasPoint.y - margin, width: margin * 2, height: margin * 2)
        return canvas.ink.strokes.contains { $0.renderBounds.intersects(probe) }
    }
}

final class PageSlotView: UIView {
    var page: NotebookPage
    /// Whether the app is showing light paper dark. The slot is made again when that changes.
    let night: Bool
    var paper: PagePaperView?
    var card: BoardCardView?
    weak var canvas: PageCanvasView?
    /// Paired overlay above `StackInkView` in continuous stack mode; nil in solo/single mode.
    var overInk: PageOverlaySlotView?
    /// Where over-ink per-page views live: `overInk` in continuous stack mode, or `self` in solo/single mode.
    var overlayHost: UIView { overInk ?? self }
    /// Per-page VoiceOver proxy in continuous stack mode.
    var inkAccessibility: PageInkAccessibilityView?
    var findView: FindHighlightView?
    var agentView: AgentMarksView?
    private(set) var itemViews: [UUID: PageItemView] = [:]
    /// The items of other pages that reach onto this one (see `PageReach`), as they lie on it, back to front.
    private(set) var visitors: [PageReach.Visitor] = []
    /// How they are drawn: like the page's own, under them and under the ink, or over the ink for tape. They take no
    /// touches; the page finds them for a tap or a hold and picks up the item on its own page.
    private(set) var visitorViews: [UUID: PageItemView] = [:]
    /// The item being dragged or changed, drawn whole by its own page while that page is lifted, so its old part here
    /// is put away until it is let go.
    var hiddenVisitor: UUID? {
        didSet { for (id, view) in visitorViews { view.isHidden = id == hiddenVisitor } }
    }

    /// Pictures, stickers, text and links sit above the paper and below the canvas, back to front. Study tape sits
    /// above the canvas, so it covers the ink.
    func syncItems(assets: URL, scale: CGFloat, links: LinkTitles, lifted: Set<UUID>, drawing: PKDrawing? = nil, onActivate: @escaping (UUID) -> Void) {
        let items = page.items.filter { $0.content != .unknown }
        let keep = Set(items.map(\.id))
        for (id, view) in itemViews where !keep.contains(id) {
            view.removeFromSuperview()
            itemViews[id] = nil
        }
        for item in items {
            let view = itemViews[item.id] ?? PageItemView(item: item, assets: assets)
            let stale = drawing.flatMap { d in item.check.map { $0.isStale(for: d) } } ?? false
            view.update(item, onDark: page.isDark(night: night), links: links, lifted: lifted.contains(item.id), stale: stale)
            view.onActivate = onActivate
            view.layout(scale: scale)
            itemViews[item.id] = view
            if item.isOverInk {
                continue
            } else if let canvas, canvas.superview === self {
                insertSubview(view, belowSubview: canvas.lowest)
            } else {
                addSubview(view)
            }
        }
        raiseTape()
    }

    /// Puts the tape back over the ink, after either was added. In single/solo mode each goes just above the canvas;
    /// in continuous stack mode each goes in `overInk` (which already sits above `StackInkView`), below selection,
    /// crop, typing, find and tutor views. Tape reaching onto the page from another lies under the page's own.
    func raiseTape() {
        let own = page.items.reversed().filter(\.isOverInk).compactMap { itemViews[$0.id] }
        let visiting = visitors.reversed().filter(\.item.isOverInk).compactMap { visitorViews[$0.item.id] }
        let host = overlayHost
        if host === overInk {
            // Inserting top-to-bottom at index 0 leaves visiting tape at the back, own tape above it,
            // and all tape below selection, crop, text editing, find highlights, and tutor marks.
            for view in own + visiting { host.insertSubview(view, at: 0) }
            return
        }
        for view in own + visiting {
            if let canvas, canvas.superview === self { insertSubview(view, aboveSubview: canvas) } else { addSubview(view) }
        }
    }

    /// Shows the items of other pages that reach onto this one; `force` goes over them again even when they haven't
    /// moved, as when the links they show were renamed.
    func syncVisitors(_ visitors: [PageReach.Visitor], assets: URL, scale: CGFloat, links: LinkTitles, lifted: Set<UUID>, force: Bool = false) {
        guard force || visitors != self.visitors else { return }
        self.visitors = visitors
        let keep = Set(visitors.map(\.item.id))
        for (id, view) in visitorViews where !keep.contains(id) {
            view.removeFromSuperview()
            visitorViews[id] = nil
        }
        // Each goes in just above the paper, so going from the front back leaves the first at the back.
        for visitor in visitors.reversed() {
            let item = visitor.item
            let view = visitorViews[item.id] ?? PageItemView(item: item, assets: assets)
            view.update(item, onDark: page.isDark(night: night), links: links, lifted: lifted.contains(item.id))
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
            view.isHidden = item.id == hiddenVisitor
            view.layout(scale: scale)
            visitorViews[item.id] = view
            guard !item.isOverInk else { continue }
            if let paper, paper.superview === self { insertSubview(view, aboveSubview: paper) } else { insertSubview(view, at: 0) }
        }
        raiseTape()
    }

    func refreshCheckStaleness(items: [PageItem], drawing: PKDrawing?, links: LinkTitles, lifted: Set<UUID>, scale: CGFloat) {
        guard let drawing else { return }
        for item in items {
            guard let check = item.check, let view = itemViews[item.id] else { continue }
            view.update(item, onDark: page.isDark(night: night), links: links,
                        lifted: lifted.contains(item.id), stale: check.isStale(for: drawing))
            view.layout(scale: scale)
        }
    }

    func showLifted(_ lifted: Set<UUID>, links: LinkTitles) {
        for item in page.items where item.isOverInk {
            itemViews[item.id]?.update(item, onDark: page.isDark(night: night), links: links, lifted: lifted.contains(item.id))
        }
        for visitor in visitors where visitor.item.isOverInk {
            visitorViews[visitor.item.id]?.update(visitor.item, onDark: page.isDark(night: night), links: links, lifted: lifted.contains(visitor.item.id))
            visitorViews[visitor.item.id]?.isUserInteractionEnabled = false
            visitorViews[visitor.item.id]?.isAccessibilityElement = false
        }
    }

    func layoutItems(scale: CGFloat) {
        for view in itemViews.values { view.layout(scale: scale) }
        for view in visitorViews.values { view.layout(scale: scale) }
    }

    /// While the page is lifted, drawing past its edge, the selection and the crop there still take touches; nothing
    /// else of the page does past its edge.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if let hit = super.hitTest(point, with: event) { return hit }
        guard !clipsToBounds, isUserInteractionEnabled, !isHidden, alpha > 0.01 else { return nil }
        for view in subviews.reversed() where view is ItemSelectionView || view is ItemCropView {
            if let hit = view.hitTest(convert(point, to: view), with: event) { return hit }
        }
        return nil
    }

    init(page: NotebookPage, night: Bool = false) {
        self.page = page
        self.night = night
        super.init(frame: .zero)
        backgroundColor = PageRenderer.paperColor(page.effectivePaperColor, night: page.turnsDark(night))
        clipsToBounds = true
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) { fatalError() }
}

extension CATransaction {
    /// Makes layer changes at once, without their implicit animations.
    static func withoutActions(_ changes: () -> Void) {
        begin()
        setDisableActions(true)
        changes()
        commit()
    }
}

extension UIView {
    /// Sets bounds and centre with the view unturned, then turns it by `transform`.
    func placeTurned(bounds: CGRect, center: CGPoint, transform: CGAffineTransform) {
        self.transform = .identity
        self.bounds = bounds
        self.center = center
        self.transform = transform
    }
}
