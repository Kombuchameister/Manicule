import UIKit
import UIKit.UIGestureRecognizerSubclass
import PencilKit

/// How long each touch on the pages rested before it lifted, and which rest the stroke ended with: the Pencil's, or a
/// finger's when fingers draw and it was alone on the pages, so a resting palm or thumb never counts.
struct TouchRests {
    static let slop: CGFloat = 6
    /// How far apart the touch's clock and the stroke's may read.
    static let clockSlack: TimeInterval = 0.1

    private struct Touch {
        let landed: TimeInterval
        var anchor: CGPoint
        var restingSince: TimeInterval
        let isPencil: Bool
        var counts: Bool
    }

    private var down: [AnyHashable: Touch] = [:]
    private var last: (duration: TimeInterval, landed: TimeInterval, endedAt: TimeInterval, isPencil: Bool)?
    private var pencilLifted = -TimeInterval.infinity

    /// Every touch has lifted.
    var isEmpty: Bool { down.isEmpty }

    /// The Pencil is on the pages, or left them less than `window` before `now`.
    func pencilIsNear(at now: TimeInterval, within window: TimeInterval) -> Bool {
        down.values.contains(where: \.isPencil) || now - pencilLifted < window
    }

    mutating func began(_ touch: AnyHashable, isPencil: Bool, fingersDraw: Bool, at point: CGPoint, time: TimeInterval) {
        let alone = down.isEmpty
        if isPencil {
            for key in down.keys { down[key]?.counts = false }
            last = nil
        } else if fingersDraw {
            for key in down.keys where down[key]?.isPencil == false { down[key]?.counts = false }
            if last?.isPencil == false { last = nil }
        }
        down[touch] = Touch(landed: time, anchor: point, restingSince: time, isPencil: isPencil, counts: isPencil || (fingersDraw && alone))
    }

    mutating func moved(_ touch: AnyHashable, to point: CGPoint, time: TimeInterval) {
        guard let anchor = down[touch]?.anchor, hypot(point.x - anchor.x, point.y - anchor.y) > Self.slop else { return }
        down[touch]?.anchor = point
        down[touch]?.restingSince = time
    }

    mutating func ended(_ touch: AnyHashable, time: TimeInterval) {
        guard let ended = down.removeValue(forKey: touch) else { return }
        if ended.isPencil { pencilLifted = time }
        guard ended.counts else { return }
        last = (time - ended.restingSince, ended.landed, time, ended.isPencil)
    }

    mutating func cancelled(_ touch: AnyHashable, time: TimeInterval) {
        if down.removeValue(forKey: touch)?.isPencil == true { pencilLifted = time }
    }

    /// Forgets the touches that are down, but not the rest waiting to be taken.
    mutating func lift() { down.removeAll() }

    /// The rest the last stroke ended with, once: if it ended less than `window` before `now`, and its touch was down when `strokeBegan`.
    mutating func take(at now: TimeInterval, within window: TimeInterval, strokeBegan: TimeInterval? = nil) -> TimeInterval? {
        defer { last = nil }
        guard let last, now - last.endedAt < window else { return nil }
        if let strokeBegan, !(last.landed - Self.clockSlack...last.endedAt + Self.clockSlack).contains(strokeBegan) { return nil }
        return last.duration
    }
}

/// One finger alone on the pages, dragged as far as a stroke would go and lifted.
struct FingerDrag {
    /// How far the finger goes, in points on the screen, to be more than a tap.
    static let reach: CGFloat = 20

    private var start: CGPoint?
    private var touches = 0
    private var reached = false

    mutating func began(isPencil: Bool, at point: CGPoint) {
        touches += 1
        start = touches == 1 && !isPencil ? point : nil
    }

    mutating func moved(to point: CGPoint) {
        guard let start, hypot(point.x - start.x, point.y - start.y) > Self.reach else { return }
        reached = true
    }

    mutating func cancelled() { start = nil }

    /// Every touch has lifted: whether they were one finger's drag. It starts afresh.
    mutating func lifted() -> Bool {
        defer { self = FingerDrag() }
        return start != nil && reached
    }
}

/// The touch drawing a stroke, followed while it is down: the points it went through, and whether it has kept still
/// for as long as Draw and Hold asks.
struct StillPen {
    /// How far the pen may wander, in points on the screen, and still be keeping still.
    static let slop: CGFloat = TouchRests.slop

    private(set) var touch: AnyHashable?
    private var isPencil = false
    private(set) var points: [CGPoint] = []
    private var anchor: CGPoint = .zero
    private var stillSince: TimeInterval = 0
    /// What the touch drew has been taken, by the shape it was straightened into: it then only follows the pen.
    private(set) var isTaken = false
    /// Nothing was made of the last time it kept still: it has to move before it is looked at again.
    private(set) var waitsForMove = false

    /// A Pencil always draws; a finger only where fingers draw and when it is alone. A second finger is a pinch or a pan,
    /// and a palm under the Pencil is nothing.
    mutating func began(_ touch: AnyHashable, isPencil: Bool, fingersDraw: Bool, alone: Bool, at point: CGPoint, time: TimeInterval) {
        if isPencil || fingersDraw && alone {
            guard !isTaken else { return }
            self = StillPen()
            self.touch = touch
            self.isPencil = isPencil
            points = [point]
            anchor = point
            stillSince = time
        } else if !self.isPencil, !isTaken, self.touch != nil {
            self = StillPen()
        }
    }

    /// Returns whether `touch` is the one followed.
    @discardableResult
    mutating func moved(_ touch: AnyHashable, to point: CGPoint, time: TimeInterval) -> Bool {
        guard touch == self.touch else { return false }
        if !isTaken { points.append(point) }
        if hypot(point.x - anchor.x, point.y - anchor.y) > Self.slop {
            anchor = point
            stillSince = time
            waitsForMove = false
        }
        return true
    }

    /// The points drawn, if the pen has kept still since `delay` before `now` and nothing has taken them yet.
    func still(at now: TimeInterval, for delay: TimeInterval) -> [CGPoint]? {
        guard touch != nil, !isTaken, !waitsForMove, now - stillSince >= delay - 0.01 else { return nil }
        return points
    }

    /// How long until the pen will have kept still for `delay`, if it keeps still.
    func remaining(at now: TimeInterval, for delay: TimeInterval) -> TimeInterval { max(delay - (now - stillSince), 0) }

    mutating func take() { isTaken = true }

    mutating func decline() { waitsForMove = true }

    /// The touch lifted or was cancelled: returns whether what it drew had been taken. It starts afresh.
    mutating func ended(_ touch: AnyHashable) -> Bool? {
        guard touch == self.touch else { return nil }
        defer { self = StillPen() }
        return isTaken
    }
}

/// Watches the touches on the pages, without ever recognising: it reports how long the stroke rested before lifting, and a lone finger's drag.
final class StrokeHoldRecognizer: UIGestureRecognizer {
    private var rests = TouchRests()
    private var drag = FingerDrag()
    private var pen = StillPen()
    private var stillTimer: Timer?
    /// Draw and Hold with the pen still down: called once the touch drawing a stroke has kept still for
    /// `ShapeSnap.holdDuration`, with the points it went through in this recogniser's view. Returns whether it took
    /// the stroke; the pen is then reported to `onHeldPenMoved` until it lifts, and `onHeldPenLifted` is called.
    var onPenHeld: (([CGPoint]) -> Bool)?
    var onHeldPenMoved: ((CGPoint) -> Void)?
    var onHeldPenLifted: (() -> Void)?
    /// Called when a touch lands on the pages, before anything is made of it.
    var onTouchDown: (() -> Void)?
    /// Called as the Pencil lands on the pages.
    var onPencilDown: (() -> Void)?
    /// Called when one finger alone on the pages has dragged and lifted.
    var onFingerDrag: (() -> Void)?
    /// Whether a finger draws as well as the Pencil, asked as each touch lands.
    var fingersDraw: () -> Bool = { false }

    /// Taken in place of the next stroke's rest, for tests, which have no touches.
    var nextRest: TimeInterval?

    /// A tap of fingers while the Pencil writes, or just after, is the writing hand's palm.
    func pencilIsNear(within window: TimeInterval = 0.5) -> Bool {
        rests.pencilIsNear(at: ProcessInfo.processInfo.systemUptime, within: window)
    }

    /// The rest at the end of `stroke`, once, if the touch that drew it rested and lifted less than `window` ago.
    func takeHold(for stroke: PKStroke?, within window: TimeInterval = 2) -> TimeInterval? {
        if let rest = nextRest {
            nextRest = nil
            return rest
        }
        let now = ProcessInfo.processInfo.systemUptime
        return rests.take(at: now, within: window, strokeBegan: stroke.map { now + $0.path.creationDate.timeIntervalSinceNow })
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        onTouchDown?()
        let fingersDraw = fingersDraw()
        for touch in touches {
            let isPencil = touch.type == .pencil
            if isPencil { onPencilDown?() }
            drag.began(isPencil: isPencil, at: touch.location(in: nil))
            pen.began(ObjectIdentifier(touch), isPencil: isPencil, fingersDraw: fingersDraw, alone: rests.isEmpty, at: touch.location(in: view), time: touch.timestamp)
            rests.began(ObjectIdentifier(touch), isPencil: isPencil, fingersDraw: fingersDraw, at: touch.location(in: view), time: touch.timestamp)
        }
        waitForStillPen()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            rests.moved(ObjectIdentifier(touch), to: touch.location(in: view), time: touch.timestamp)
            drag.moved(to: touch.location(in: nil))
            for sample in event.coalescedTouches(for: touch) ?? [touch] {
                pen.moved(ObjectIdentifier(touch), to: sample.location(in: view), time: sample.timestamp)
            }
            if pen.touch == AnyHashable(ObjectIdentifier(touch)), pen.isTaken { onHeldPenMoved?(touch.location(in: view)) }
        }
        waitForStillPen()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            rests.ended(ObjectIdentifier(touch), time: touch.timestamp)
            penEnded(touch)
        }
        guard rests.isEmpty else { return }
        if drag.lifted() { onFingerDrag?() }
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            rests.cancelled(ObjectIdentifier(touch), time: touch.timestamp)
            penEnded(touch)
        }
        drag.cancelled()
        if rests.isEmpty { state = .failed }
    }

    override func reset() {
        rests.lift()
        drag = FingerDrag()
        if pen.isTaken { onHeldPenLifted?() }
        pen = StillPen()
        stillTimer?.invalidate()
        stillTimer = nil
    }

    private func penEnded(_ touch: UITouch) {
        guard let taken = pen.ended(ObjectIdentifier(touch)) else { return }
        stillTimer?.invalidate()
        stillTimer = nil
        if taken { onHeldPenLifted?() }
    }

    /// Checks on the pen once it may have kept still long enough, and again for as long as it is moving.
    private func waitForStillPen() {
        guard stillTimer == nil, pen.touch != nil, !pen.isTaken, !pen.waitsForMove, onPenHeld != nil else { return }
        let delay = pen.remaining(at: ProcessInfo.processInfo.systemUptime, for: ShapeSnap.holdDuration)
        stillTimer = Timer.scheduledTimer(withTimeInterval: max(delay, 0.02), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.stillTimerFired() }
        }
    }

    private func stillTimerFired() {
        stillTimer = nil
        if let points = pen.still(at: ProcessInfo.processInfo.systemUptime, for: ShapeSnap.holdDuration) {
            if onPenHeld?(points) == true { pen.take() }
            // Nothing was made of it: the pen has to move and keep still again.
            else { pen.decline() }
        }
        waitForStillPen()
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}

/// Whether the touches on a canvas are one finger alone, which may open PencilKit's touch and hold on handwriting
/// (Select All, Insert Space). A resting palm, a second finger or the Pencil's hand never does.
struct LoneFingerHold {
    /// A touch wider than this is the side of a hand, not a fingertip.
    static let palmRadius: CGFloat = 22
    /// How long after the first touch lands the touches are judged, before the hold's own half second.
    static let judgingDelay: TimeInterval = 0.35

    private var fingers: [AnyHashable: CGFloat] = [:]
    private var pencils: Set<AnyHashable> = []
    private var wasCrowded = false

    /// Something is down.
    var isTouching: Bool { !fingers.isEmpty || !pencils.isEmpty }

    /// A lone fingertip may hold; anything more, now or since the touches began, may not.
    var isLoneFinger: Bool {
        !wasCrowded && pencils.isEmpty && fingers.count == 1 && fingers.values.allSatisfy { $0 < Self.palmRadius }
    }

    mutating func began(_ touch: AnyHashable, isPencil: Bool, radius: CGFloat) {
        if isPencil { pencils.insert(touch) } else { fingers[touch] = radius }
        if !isLoneFinger { wasCrowded = true }
    }

    mutating func moved(_ touch: AnyHashable, radius: CGFloat) {
        guard fingers[touch] != nil else { return }
        fingers[touch] = max(fingers[touch] ?? 0, radius)
        if !isLoneFinger { wasCrowded = true }
    }

    mutating func ended(_ touch: AnyHashable) {
        fingers[touch] = nil
        pencils.remove(touch)
    }
}

/// Stands between the touches and PencilKit's touch and hold on handwriting: the hold waits for this to fail, which it
/// does only for one fingertip alone. A palm, a second finger or the Pencil's hand makes it begin instead, so the hold is off.
final class LoneFingerHoldGuard: UIGestureRecognizer {
    /// The names PencilKit gives the recognisers that open the handwriting menu.
    static let guardedNames: Set<String> = ["com.apple.PencilKit.longPressToSelectToken", "com.apple.PencilKit.knobBrush"]

    private var hold = LoneFingerHold()
    private var judging: Task<Void, Never>?

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    /// Makes every hold in `view` wait for this guard. Returns how many were found.
    @discardableResult
    func guardHolds(in view: UIView) -> Int {
        var found = 0
        for recognizer in view.gestureRecognizers ?? [] where recognizer.name.map(Self.guardedNames.contains) == true {
            recognizer.require(toFail: self)
            found += 1
        }
        return view.subviews.reduce(found) { $0 + guardHolds(in: $1) }
    }

    /// Stops every hold in `view` that is waiting or under way, so its menu can't open over another.
    static func cancelHolds(in view: UIView) {
        for recognizer in view.gestureRecognizers ?? [] where recognizer.isEnabled && recognizer.name.map(guardedNames.contains) == true {
            recognizer.isEnabled = false
            recognizer.isEnabled = true
        }
        view.subviews.forEach(cancelHolds)
    }

    private func judge() {
        guard state == .possible else { return }
        state = hold.isLoneFinger ? .failed : .began
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches { hold.began(ObjectIdentifier(touch), isPencil: touch.type == .pencil, radius: touch.majorRadius) }
        if !hold.isLoneFinger, state == .possible { state = .began }
        guard judging == nil else { return }
        judging = Task { [weak self] in
            try? await Task.sleep(for: .seconds(LoneFingerHold.judgingDelay))
            guard !Task.isCancelled else { return }
            self?.judge()
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches { hold.moved(ObjectIdentifier(touch), radius: touch.majorRadius) }
        if !hold.isLoneFinger, state == .possible { state = .began }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches { hold.ended(ObjectIdentifier(touch)) }
        guard !hold.isTouching else { return }
        state = state == .possible ? .failed : .ended
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches { hold.ended(ObjectIdentifier(touch)) }
        guard !hold.isTouching else { return }
        state = state == .possible ? .failed : .cancelled
    }

    override func reset() {
        judging?.cancel()
        judging = nil
        hold = LoneFingerHold()
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}
