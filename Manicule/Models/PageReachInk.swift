import Foundation
import PencilKit

/// Handwriting crosses pages the way items do (see `PageReach`): a stroke belongs to the page it was begun on, which
/// keeps all of it, the part past its edge included, and the page it runs onto draws that part too, under its own ink.
extension PageReach {
    /// Whether the ink reaches past the page's top ("u") or its foot ("d"), with a fingerprint of the strokes that do,
    /// so a neighbour's thumbnail is drawn again when they change. Nil when none does.
    static func inkReach(of drawing: PKDrawing, pageSize: CGSize) -> String? {
        var up = false, down = false, print = ""
        for stroke in drawing.strokes {
            let box = stroke.renderBounds
            guard !box.isNull, box.minY < -0.5 || box.maxY > pageSize.height + 0.5 else { continue }
            up = up || box.minY < -0.5
            down = down || box.maxY > pageSize.height + 0.5
            print += "\(Int(box.minX)),\(Int(box.minY)),\(Int(box.width)),\(Int(box.height)),\(stroke.path.count);"
        }
        guard up || down else { return nil }
        return (up ? "u" : "") + (down ? "d" : "") + ":" + String(fnv1a(print), radix: 16)
    }

    /// The pages whose ink can reach onto the page at `index`: the pages near enough above and below it, not
    /// whiteboards. With `marked`, only those whose saved ink is known to reach its way.
    static func inkNeighbours(of index: Int, in pages: [NotebookPage], frames: [CGRect], marked: Bool = false) -> [Int] {
        guard pages.indices.contains(index), frames.indices.contains(index), !pages[index].isBoard, !frames[index].isEmpty else { return [] }
        let host = frames[index]
        return pages.indices.filter { other in
            guard other != index, frames.indices.contains(other), !pages[other].isBoard, !frames[other].isEmpty else { return false }
            let frame = frames[other]
            guard distance(between: frame, and: host) < reach(of: pages[other]) else { return false }
            guard marked else { return true }
            guard let reach = pages[other].inkReach else { return false }
            let flags = reach.prefix { $0 != ":" }
            return frame.midY < host.midY ? flags.contains("d") : flags.contains("u")
        }
    }

    /// The strokes of other pages that reach onto the page at `index`, placed in its points, back to front: the pages
    /// above it first. `ink` gives a page's ink, or nil when it isn't at hand.
    static func visitingInk(onto index: Int, in pages: [NotebookPage], frames: [CGRect]? = nil,
                            ink: (NotebookPage) -> PKDrawing?) -> [PKStroke] {
        let frames = frames ?? Self.frames(pages)
        var found: [PKStroke] = []
        for other in inkNeighbours(of: index, in: pages, frames: frames) {
            guard let drawing = ink(pages[other]), !drawing.strokes.isEmpty else { continue }
            let frame = frames[other], host = frames[index], size = pages[other].size
            let shift = CGAffineTransform(translationX: frame.minX - host.minX, y: frame.minY - host.minY)
            for stroke in drawing.strokes {
                let box = stroke.renderBounds
                // Only a stroke past its own page's top or foot can reach another page.
                guard !box.isNull, box.minY < 0 || box.maxY > size.height else { continue }
                let overlap = box.offsetBy(dx: frame.minX, dy: frame.minY).intersection(host)
                guard !overlap.isNull, overlap.width > 0, overlap.height > 0.5 else { continue }
                var placed = stroke
                placed.transform = stroke.transform.concatenating(shift)
                found.append(placed)
            }
        }
        return found
    }

    /// A page's ink as it is drawn alone, in a thumbnail or an export: its own strokes over those of other pages that
    /// reach onto it. For drawing only; never saved.
    static func shownInk(_ own: PKDrawing, of page: NotebookPage, in pages: [NotebookPage], frames: [CGRect]? = nil,
                         ink: (NotebookPage) -> PKDrawing?) -> PKDrawing {
        guard let index = pages.firstIndex(where: { $0.id == page.id }) else { return own }
        let visiting = visitingInk(onto: index, in: pages, frames: frames, ink: ink)
        return visiting.isEmpty ? own : PKDrawing(strokes: visiting + own.strokes)
    }
}

extension NotebookPage {
    /// What `PageReach.inkReach(of:pageSize:)` made of the page's ink when it was last saved or read.
    var inkReach: String? {
        get { extra["inkReach"]?.stringValue }
        set { extra["inkReach"] = newValue.map(JSONValue.string) }
    }

    /// On a copy made to be drawn (`PageReach.shown`), what the saved ink of the pages beside it that reaches onto it
    /// is; it names the copy's thumbnail apart from the page's own. Never saved.
    var reachingInk: String? {
        get { extra["reachingInk"]?.stringValue }
        set { extra["reachingInk"] = newValue.map(JSONValue.string) }
    }
}
