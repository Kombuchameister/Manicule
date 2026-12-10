import Foundation
import CoreGraphics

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
    ///
    /// Ink reaching onto it from the pages beside it is drawn from their ink (`shownInk`); the copy carries what their
    /// saved ink is known to reach (`reachingInk`), so its thumbnail is drawn again when that changes.
    static func shown(_ page: NotebookPage, in pages: [NotebookPage], frames: [CGRect]? = nil) -> NotebookPage {
        guard let index = pages.firstIndex(where: { $0.id == page.id }) else { return page }
        let frames = frames ?? Self.frames(pages)
        let visitors = visitors(onto: index, in: pages, frames: frames)
        let inking = inkNeighbours(of: index, in: pages, frames: frames, marked: true)
        guard !visitors.isEmpty || !inking.isEmpty else { return page }
        var shown = page
        if !visitors.isEmpty { shown.items = visitors.map(\.item) + page.items }
        if !inking.isEmpty { shown.reachingInk = inking.map { "\(pages[$0].id.uuidString.prefix(8))\(pages[$0].inkReach ?? "")" }.joined(separator: "|") }
        return shown
    }

    /// How far past its page an item of `page` can reach: its middle stays on the page, and its longest side is held
    /// to half again the page's longer side, so its far corner is never further than that.
    static func reach(of page: NotebookPage) -> CGFloat {
        max(page.size.width, page.size.height) * 1.5
    }

    /// The gap between two frames, up and down or across, and zero where they touch or overlap.
    static func distance(between a: CGRect, and b: CGRect) -> CGFloat {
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
