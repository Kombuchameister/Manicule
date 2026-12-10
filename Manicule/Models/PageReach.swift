import Foundation
import CoreGraphics
import PencilKit

/// The pages of a notebook read as one long sheet: stacked one under another as the editor lays them out, with
/// nothing between them, and an item reaching past its page's edge lies on the next page too.
///
/// Each item still belongs to one page, the one its middle is on: that page's list holds it, so it is saved, undone
/// and exported once. Every other page it reaches draws the part of it that falls there, under that page's own items
/// and ink, so where two pages meet the item reads as one. Where it lands when it is dragged is settled by
/// `PageStackController.landing(of:from:frames:)`.
///
/// A whiteboard is not part of the sheet: nothing reaches onto it or off it.
enum PageReach {
    /// An item of another page, placed on the page it reaches.
    struct Visitor: Hashable, Sendable {
        /// The page whose list holds the item.
        let owner: UUID
        /// The item as it lies on the page it reaches, in that page's points.
        let item: PageItem
    }

    /// Every page's frame in one column, in page points, as the editor stacks them.
    static func frames(_ pages: [NotebookPage]) -> [CGRect] { PageStackLayout(pages: pages).frames }

    /// The items of other pages that reach onto the page at `index`, back to front: the pages above it first, in
    /// order, then those below. Less than half a point of overlap doesn't count.
    static func visitors(onto index: Int, in pages: [NotebookPage], frames: [CGRect]? = nil) -> [Visitor] {
        guard pages.indices.contains(index), !pages[index].isBoard else { return [] }
        let frames = frames ?? Self.frames(pages)
        guard frames.indices.contains(index), !frames[index].isEmpty else { return [] }
        let host = frames[index]
        var found: [Visitor] = []
        for (other, page) in pages.enumerated() where other != index && page.hasItems && !page.isBoard && frames.indices.contains(other) {
            let frame = frames[other]
            guard !frame.isEmpty, distance(between: frame, and: host) < reach(of: page) else { continue }
            let shift = CGVector(dx: frame.minX - host.minX, dy: frame.minY - host.minY)
            for item in page.items where item.content != .unknown {
                let overlap = item.boundingBox.offsetBy(dx: frame.minX, dy: frame.minY).intersection(host)
                guard !overlap.isNull, overlap.width > 0.5, overlap.height > 0.5 else { continue }
                var placed = item
                placed.center = CGPoint(x: item.center.x + shift.dx, y: item.center.y + shift.dy)
                found.append(Visitor(owner: page.id, item: placed))
            }
        }
        return found
    }

    /// `page` as it is drawn alone, in a thumbnail or an export: its own items over the parts of other pages' items
    /// that reach onto it, where it stands in `pages`. A page that isn't among them is drawn as it is. For drawing
    /// only; never saved.
    static func shown(_ page: NotebookPage, in pages: [NotebookPage], frames: [CGRect]? = nil) -> NotebookPage {
        guard let index = pages.firstIndex(where: { $0.id == page.id }) else { return page }
        let visitors = visitors(onto: index, in: pages, frames: frames)
        guard !visitors.isEmpty else { return page }
        var shown = page
        shown.items = visitors.map(\.item) + page.items
        return shown
    }

    /// `own` together with any strokes from immediate neighbouring pages that overhang onto `pages[index]`,
    /// translated into `pages[index]`'s own points for rendering only (never saved). Whiteboards never exchange ink.
    static func ink(for index: Int, in pages: [NotebookPage], frames: [CGRect]? = nil, own: PKDrawing,
                    neighbor: (Int) -> PKDrawing?) -> PKDrawing {
        guard pages.indices.contains(index), !pages[index].isBoard else { return own }
        let frames = frames ?? Self.frames(pages)
        guard frames.indices.contains(index), !frames[index].isEmpty else { return own }
        let host = frames[index]
        let localHost = CGRect(origin: .zero, size: host.size)
        var visiting: [PKStroke] = []
        for other in [index - 1, index + 1]
        where pages.indices.contains(other) && !pages[other].isBoard && frames.indices.contains(other) && !frames[other].isEmpty {
            guard let otherInk = neighbor(other), !otherInk.strokes.isEmpty else { continue }
            let shift = CGVector(dx: frames[other].minX - host.minX, dy: frames[other].minY - host.minY)
            guard otherInk.bounds.offsetBy(dx: shift.dx, dy: shift.dy).intersects(localHost) else { continue }
            for stroke in otherInk.strokes where stroke.renderBounds.offsetBy(dx: shift.dx, dy: shift.dy).intersects(localHost) {
                visiting.append(StackInk.translated(stroke, by: shift))
            }
        }
        return visiting.isEmpty ? own : PKDrawing(strokes: visiting + own.strokes)
    }

    /// Async counterpart of `ink(for:in:frames:own:neighbor:)` for `@MainActor` callers loading neighbouring ink from disk.
    @MainActor
    static func ink(for index: Int, in pages: [NotebookPage], frames: [CGRect]? = nil, own: PKDrawing,
                    load: @MainActor (Int) async -> PKDrawing?) async -> PKDrawing {
        guard pages.indices.contains(index), !pages[index].isBoard else { return own }
        let frames = frames ?? Self.frames(pages)
        guard frames.indices.contains(index), !frames[index].isEmpty else { return own }
        let host = frames[index]
        let localHost = CGRect(origin: .zero, size: host.size)
        var visiting: [PKStroke] = []
        for other in [index - 1, index + 1]
        where pages.indices.contains(other) && !pages[other].isBoard && frames.indices.contains(other) && !frames[other].isEmpty {
            guard let otherInk = await load(other), !otherInk.strokes.isEmpty else { continue }
            let shift = CGVector(dx: frames[other].minX - host.minX, dy: frames[other].minY - host.minY)
            guard otherInk.bounds.offsetBy(dx: shift.dx, dy: shift.dy).intersects(localHost) else { continue }
            for stroke in otherInk.strokes where stroke.renderBounds.offsetBy(dx: shift.dx, dy: shift.dy).intersects(localHost) {
                visiting.append(StackInk.translated(stroke, by: shift))
            }
        }
        return visiting.isEmpty ? own : PKDrawing(strokes: visiting + own.strokes)
    }

    /// How far past its page an item of `page` can reach: its middle stays on the page, and its longest side is held
    /// to half again the page's longer side, so its far corner is never further than that.
    static func reach(of page: NotebookPage) -> CGFloat {
        max(page.size.width, page.size.height) * 1.5
    }

    /// The gap between two frames, up and down or across, and zero where they touch or overlap.
    private static func distance(between a: CGRect, and b: CGRect) -> CGFloat {
        let dy = max(0, a.minY - b.maxY, b.minY - a.maxY), dx = max(0, a.minX - b.maxX, b.minX - a.maxX)
        return max(dx, dy)
    }
}

extension PageItem {
    /// Whether the item reaches past the edges of a page of `size`.
    func overhangs(_ size: CGSize) -> Bool {
        !CGRect(origin: .zero, size: size).insetBy(dx: -0.5, dy: -0.5).contains(boundingBox)
    }
}
