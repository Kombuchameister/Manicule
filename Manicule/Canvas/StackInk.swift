import UIKit
import PencilKit

/// Pure geometry, coordinate projection, stroke ownership, and auto-append rules for the continuous stack canvas.
///
/// The stack canvas renders the live window of pages (`visible ± 1`) in one coordinate space so a stroke written
/// across a page boundary draws live and stays visible across both pages. Saving remains per-page in page-local
/// points: every newly written stroke belongs to the page it begins on.
enum StackInk {
    /// Maximum vertical span of one canvas chunk before its origin rebases, in stack points.
    /// Matches `Whiteboard`'s proven 40,000 pt ceiling (with `chunkMargin` below).
    static let chunkSpan: CGFloat = 32_000
    /// Hysteresis margin applied when rebasing `originY`, so scrolling near a chunk edge never thrashes.
    static let chunkMargin: CGFloat = 8_000

    /// Writing within this share of the last page's height (capped at `autoAppendMaxThreshold` pt) appends a new page.
    static let autoAppendFraction: CGFloat = 0.25
    static let autoAppendMaxThreshold: CGFloat = 180

    /// Keeps `current` while `[windowTop, windowBottom]` lies within `[current, current + chunkSpan]`;
    /// otherwise rebases to place `windowTop` roughly `chunkMargin` below the new chunk origin.
    static func chunkOrigin(current: CGFloat, windowTop: CGFloat, windowBottom: CGFloat) -> CGFloat {
        if windowTop >= current, windowBottom <= current + chunkSpan { return current }
        return max(0, (windowTop - chunkMargin).rounded(.down))
    }

    /// Height of the active canvas chunk in stack points.
    static func chunkHeight(stackHeight: CGFloat, originY: CGFloat) -> CGFloat {
        max(min(stackHeight - originY, chunkSpan + chunkMargin), 1)
    }

    /// Computes the viewport-sized canvas window (`frame` in `contentView`), `contentSize`, and `contentOffset`
    /// for a stack canvas whose chunk starts at `originY` (in stack points).
    static func windowPlacement(viewport: CGRect, stackSize: CGSize, originY: CGFloat, scale: CGFloat,
                                displayScale: CGFloat) -> (frame: CGRect, contentSize: CGSize, offset: CGPoint) {
        let pixel = 1 / max(displayScale, 1)
        let fullWidth = max(stackSize.width * scale, 1)
        let chunkOriginScaled = originY * scale
        let chunkHeightScaled = chunkHeight(stackHeight: stackSize.height, originY: originY) * scale
        let width = min(fullWidth, (max(viewport.width, 0) / pixel).rounded(.up) * pixel)
        let height = min(chunkHeightScaled, (max(viewport.height, 0) / pixel).rounded(.up) * pixel)
        let x = min(max((viewport.minX / pixel).rounded(.down) * pixel, 0), max(fullWidth - width, 0))
        let localMinY = viewport.minY - chunkOriginScaled
        let localY = min(max((localMinY / pixel).rounded(.down) * pixel, 0), max(chunkHeightScaled - height, 0))
        let frame = CGRect(x: x, y: chunkOriginScaled + localY, width: width, height: height)
        let contentSize = CGSize(width: fullWidth, height: chunkHeightScaled)
        let offset = CGPoint(x: x, y: localY)
        return (frame, contentSize, offset)
    }

    /// Translates `stroke` by `delta` in its current coordinate space.
    static func translated(_ stroke: PKStroke, by delta: CGVector) -> PKStroke {
        guard delta.dx != 0 || delta.dy != 0 else { return stroke }
        var copy = stroke
        copy.transform = stroke.transform.concatenating(CGAffineTransform(translationX: delta.dx, y: delta.dy))
        return copy
    }

    /// Translates every stroke of `drawing` by `delta`.
    static func translated(_ drawing: PKDrawing, by delta: CGVector) -> PKDrawing {
        guard (delta.dx != 0 || delta.dy != 0), !drawing.strokes.isEmpty else { return drawing }
        return PKDrawing(strokes: drawing.strokes.map { translated($0, by: delta) })
    }

    /// The point that determines which page owns a newly written or newly split stroke (in the stroke's coordinate space).
    /// Unmasked strokes use their start point; masked fragments (from pixel-erasing) use the centre of their visible bounds.
    static func ownershipPoint(of stroke: PKStroke) -> CGPoint {
        if stroke.mask == nil, let first = stroke.path.first {
            return first.location.applying(stroke.transform)
        }
        let bounds = stroke.renderBounds
        if !bounds.isNull, !bounds.isEmpty {
            return CGPoint(x: bounds.midX, y: bounds.midY)
        }
        if let first = stroke.path.first {
            return first.location.applying(stroke.transform)
        }
        return .zero
    }

    /// Picks the page in `frames` (in stack points) that owns `stroke` (in canvas points with chunk `originY`).
    static func owner(of stroke: PKStroke, in frames: [UUID: CGRect], originY: CGFloat = 0) -> UUID? {
        let local = ownershipPoint(of: stroke)
        let stack = CGPoint(x: local.x, y: local.y + originY)
        return InkLasso.page(at: stack, frames: frames)
    }

    /// Distance from the foot of the last page within which writing appends a new page.
    static func autoAppendThreshold(for pageHeight: CGFloat) -> CGFloat {
        min(max(pageHeight, 0) * autoAppendFraction, autoAppendMaxThreshold)
    }

    /// Whether a newly written stroke whose bounds in stack points are `strokeStackBounds` nears or crosses the foot of the last page.
    static func shouldAutoAppend(strokeStackBounds: CGRect, lastPageFrame: CGRect, lastPageIsBoard: Bool) -> Bool {
        guard !lastPageIsBoard, !strokeStackBounds.isNull, !strokeStackBounds.isEmpty, !lastPageFrame.isEmpty else { return false }
        return strokeStackBounds.maxY >= lastPageFrame.maxY - autoAppendThreshold(for: lastPageFrame.height)
    }

    /// Whether two strokes represent the same stroke in the same position and shape.
    static func strokesEqual(_ a: PKStroke, _ b: PKStroke) -> Bool {
        let pa = a.path, pb = b.path
        guard pa.creationDate == pb.creationDate,
              a.randomSeed == b.randomSeed,
              a.transform == b.transform,
              pa.count == pb.count,
              (a.mask == nil) == (b.mask == nil),
              a.ink.inkType == b.ink.inkType,
              a.ink.color == b.ink.color else { return false }
        if pa.count > 0 {
            let fa = pa[0], fb = pb[0]
            if fa.location != fb.location || fa.size != fb.size || fa.opacity != fb.opacity { return false }
            let la = pa[pa.count - 1], lb = pb[pb.count - 1]
            if la.location != lb.location || la.size != lb.size || la.opacity != lb.opacity { return false }
        }
        if a.mask != nil || b.mask != nil {
            return a.renderBounds == b.renderBounds
        }
        return true
    }

    /// Whether two stroke arrays match element-for-element.
    static func strokeListsEqual(_ a: [PKStroke], _ b: [PKStroke]) -> Bool {
        guard a.count == b.count else { return false }
        for i in a.indices where !strokesEqual(a[i], b[i]) { return false }
        return true
    }
}

/// Tracks the mapping between per-page drawings in `NotebookDocument` and the combined `PKDrawing` on one `PageCanvasView`.
///
/// Works identically for a single-page canvas (`pageOrder = [id]`, `pageFrames = [id: CGRect(origin: .zero, size: ...)]`, `originY = 0`)
/// and a multi-page stack canvas (`pageOrder = livePages`, `pageFrames = stackFrames`, chunk `originY`).
struct StackInkProjection {
    private struct StrokeKey: Hashable {
        let date: Date
        let seed: UInt32
    }

    struct AddedStroke {
        let pageID: UUID
        let canvasStroke: PKStroke
        let localStroke: PKStroke
    }

    struct CommitResult {
        /// Only pages whose local `PKDrawing` actually changed.
        let changedPages: [UUID: PKDrawing]
        /// Set when the edit was a pure single-stroke addition at the end of the canvas.
        let addedStroke: AddedStroke?
    }

    private(set) var originY: CGFloat = 0
    private(set) var pageOrder: [UUID] = []
    private(set) var pageFrames: [UUID: CGRect] = [:]
    /// Each projected page's strokes in canvas coordinates, as last synchronised.
    private(set) var projectedPages: [UUID: [PKStroke]] = [:]
    /// Flat view of all projected strokes in canvas order, paired with each stroke's owner page ID.
    private(set) var projectedFlat: [(owner: UUID, stroke: PKStroke)] = []

    /// Translation from `pageID`'s page-local points into this canvas's points.
    func canvasOffset(for pageID: UUID) -> CGVector {
        guard let frame = pageFrames[pageID] else { return .zero }
        return CGVector(dx: frame.minX, dy: frame.minY - originY)
    }

    /// Translation from this canvas's points back to `pageID`'s page-local points.
    func localOffset(for pageID: UUID) -> CGVector {
        let offset = canvasOffset(for: pageID)
        return CGVector(dx: -offset.dx, dy: -offset.dy)
    }

    /// Projects `pageDrawings` for `order` into a single combined `PKDrawing` in canvas coordinates.
    mutating func project(_ pageDrawings: [UUID: PKDrawing], order: [UUID], frames: [UUID: CGRect], originY: CGFloat) -> PKDrawing {
        self.originY = originY
        self.pageOrder = order
        self.pageFrames = frames
        self.projectedPages = [:]
        self.projectedFlat = []
        var combined: [PKStroke] = []
        for id in order {
            let delta = canvasOffset(for: id)
            let local = pageDrawings[id]?.strokes ?? []
            let canvasStrokes = delta == .zero ? local : local.map { StackInk.translated($0, by: delta) }
            projectedPages[id] = canvasStrokes
            for stroke in canvasStrokes {
                projectedFlat.append((id, stroke))
                combined.append(stroke)
            }
        }
        return PKDrawing(strokes: combined)
    }

    /// Replaces one page's projected slice without re-translating other pages, returning the new combined `PKDrawing`.
    mutating func replacePage(_ pageID: UUID, with localDrawing: PKDrawing) -> PKDrawing? {
        guard pageFrames[pageID] != nil else { return nil }
        let delta = canvasOffset(for: pageID)
        let canvasStrokes = delta == .zero ? localDrawing.strokes : localDrawing.strokes.map { StackInk.translated($0, by: delta) }
        projectedPages[pageID] = canvasStrokes
        return rebuildCombined()
    }

    /// Records an in-place stroke replacement (e.g. Line Smoothness holding a reshaped stroke) so the next diff sees it as current.
    mutating func replaceProjectedStroke(on pageID: UUID, matching date: Date, with canvasStroke: PKStroke) {
        if var list = projectedPages[pageID], let idx = list.lastIndex(where: { $0.path.creationDate == date }) {
            list[idx] = canvasStroke
            projectedPages[pageID] = list
        }
        if let idx = projectedFlat.lastIndex(where: { $0.owner == pageID && $0.stroke.path.creationDate == date }) {
            projectedFlat[idx] = (pageID, canvasStroke)
        }
    }

    /// Updates `pageFrames` and `originY` in place without changing stroke ownership (used when only a blank page was appended).
    mutating func updateGeometry(order: [UUID], frames: [UUID: CGRect], originY: CGFloat) {
        self.originY = originY
        self.pageOrder = order
        self.pageFrames = frames
        for id in order where projectedPages[id] == nil {
            projectedPages[id] = []
        }
    }

    /// Diffs `currentCanvasDrawing` against the projected state, returning only the pages whose local drawings changed.
    ///
    /// - Fast path (single new stroke at the end): O(owner page strokes), touching no other page.
    /// - General path (erase, pixel-eraser split, reorder): matches surviving strokes to their original owner page
    ///   (so lasso-placed strokes never migrate), assigns newly created fragments by their visible location, and
    ///   returns every page whose drawing changed.
    mutating func commit(_ currentCanvasDrawing: PKDrawing, loadedPages: [UUID: PKDrawing]) -> CommitResult {
        let strokes = currentCanvasDrawing.strokes

        // Fast path: exactly one new stroke appended at the end, all previous strokes intact.
        if strokes.count == projectedFlat.count + 1,
           !pageOrder.isEmpty,
           projectedFlat.indices.allSatisfy({ StackInk.strokesEqual(projectedFlat[$0].stroke, strokes[$0]) }),
           let drawn = strokes.last,
           let ownerID = StackInk.owner(of: drawn, in: pageFrames, originY: originY) {
            let localDrawn = StackInk.translated(drawn, by: localOffset(for: ownerID))
            let before = loadedPages[ownerID]?.strokes ?? (projectedPages[ownerID] ?? []).map { StackInk.translated($0, by: localOffset(for: ownerID)) }
            let updated = PKDrawing(strokes: before + [localDrawn])
            projectedPages[ownerID, default: []].append(drawn)
            projectedFlat.append((ownerID, drawn))
            return CommitResult(changedPages: [ownerID: updated],
                                addedStroke: AddedStroke(pageID: ownerID, canvasStroke: drawn, localStroke: localDrawn))
        }

        // General path: match existing strokes to their original owner page.
        var byKey: [StrokeKey: [Int]] = [:]
        for (index, entry) in projectedFlat.enumerated() {
            let key = StrokeKey(date: entry.stroke.path.creationDate, seed: entry.stroke.randomSeed)
            byKey[key, default: []].append(index)
        }
        var claimed = Array(repeating: false, count: projectedFlat.count)
        var assignedOwners = Array<UUID?>(repeating: nil, count: strokes.count)

        // Pass 1: exact matches (same key, transform, path endpoints, mask, bounds).
        for (i, stroke) in strokes.enumerated() {
            let key = StrokeKey(date: stroke.path.creationDate, seed: stroke.randomSeed)
            guard let candidates = byKey[key] else { continue }
            if let match = candidates.first(where: { !claimed[$0] && StackInk.strokesEqual(projectedFlat[$0].stroke, stroke) }) {
                claimed[match] = true
                assignedOwners[i] = projectedFlat[match].owner
            }
        }

        // Pass 2: modified in-place matches (same creationDate + randomSeed, e.g. stroke partially pixel-erased).
        for (i, stroke) in strokes.enumerated() where assignedOwners[i] == nil {
            let key = StrokeKey(date: stroke.path.creationDate, seed: stroke.randomSeed)
            guard let candidates = byKey[key] else { continue }
            let unclaimed = candidates.filter { !claimed[$0] }
            guard !unclaimed.isEmpty else { continue }
            let center = CGPoint(x: stroke.renderBounds.midX, y: stroke.renderBounds.midY)
            if let best = unclaimed.min(by: { a, b in
                let ba = projectedFlat[a].stroke.renderBounds, bb = projectedFlat[b].stroke.renderBounds
                return hypot(ba.midX - center.x, ba.midY - center.y) < hypot(bb.midX - center.x, bb.midY - center.y)
            }) {
                claimed[best] = true
                assignedOwners[i] = projectedFlat[best].owner
            }
        }

        // Pass 3: genuinely new strokes (e.g. second fragment from a pixel-eraser split, or newly inserted stroke).
        var newByPage: [UUID: [PKStroke]] = [:]
        var newFlat: [(owner: UUID, stroke: PKStroke)] = []
        newFlat.reserveCapacity(strokes.count)
        for (i, stroke) in strokes.enumerated() {
            guard let ownerID = assignedOwners[i] ?? StackInk.owner(of: stroke, in: pageFrames, originY: originY) else { continue }
            newByPage[ownerID, default: []].append(stroke)
            newFlat.append((ownerID, stroke))
        }

        var changedPages: [UUID: PKDrawing] = [:]
        for id in pageOrder {
            let before = projectedPages[id] ?? []
            let after = newByPage[id] ?? []
            if !StackInk.strokeListsEqual(before, after) {
                let toLocal = localOffset(for: id)
                let localStrokes = toLocal == .zero ? after : after.map { StackInk.translated($0, by: toLocal) }
                changedPages[id] = PKDrawing(strokes: localStrokes)
            }
            projectedPages[id] = after
        }
        projectedFlat = newFlat
        return CommitResult(changedPages: changedPages, addedStroke: nil)
    }

    private mutating func rebuildCombined() -> PKDrawing {
        var combined: [PKStroke] = []
        var flat: [(owner: UUID, stroke: PKStroke)] = []
        for id in pageOrder {
            for stroke in projectedPages[id] ?? [] {
                combined.append(stroke)
                flat.append((id, stroke))
            }
        }
        projectedFlat = flat
        return PKDrawing(strokes: combined)
    }
}
