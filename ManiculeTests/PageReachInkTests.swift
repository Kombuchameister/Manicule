import XCTest
import PencilKit
@testable import Manicule

/// Handwriting crosses pages as items do: a stroke belongs to the page it was begun on, and the page it runs onto
/// draws that part of it too, in the editor, in thumbnails and in exports.
@MainActor
final class PageReachInkTests: XCTestCase {
    private let letter = PageSize.letter.points

    private func page() -> NotebookPage { NotebookPage.template(.blank, color: .white, size: .letter) }

    private func line(from a: CGPoint, to b: CGPoint, width: CGFloat = 6) -> PKStroke {
        let points = (0..<16).map { i -> PKStrokePoint in
            let t = CGFloat(i) / 15
            return PKStrokePoint(location: CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), timeOffset: TimeInterval(t),
                                 size: CGSize(width: width, height: width), opacity: 1, force: 1, azimuth: .pi / 2, altitude: 1)
        }
        return PKStroke(ink: PKInk(.pen, color: .black), path: PKStrokePath(controlPoints: points, creationDate: Date()))
    }

    func testAStrokeRunningPastThePageFootLiesOnTheNextPageAtTheSamePlace() throws {
        let across = line(from: CGPoint(x: 300, y: letter.height - 40), to: CGPoint(x: 300, y: letter.height + 40))
        let inside = line(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 200, y: 100))
        let pages = [page(), page()]
        let inks = [pages[0].id: PKDrawing(strokes: [inside, across])]
        let visiting = PageReach.visitingInk(onto: 1, in: pages) { inks[$0.id] }
        XCTAssertEqual(visiting.count, 1, "only the stroke that crosses")
        let box = try XCTUnwrap(visiting.first).renderBounds
        XCTAssertEqual(box.midX, 300, accuracy: 1)
        XCTAssertEqual(box.midY, 0, accuracy: 1, "its middle is on the line between the pages")
        XCTAssertTrue(PageReach.visitingInk(onto: 0, in: pages) { inks[$0.id] }.isEmpty, "a page never visits itself")
    }

    func testAStrokeRunningAboveThePageTopLiesOnThePageBefore() throws {
        let up = line(from: CGPoint(x: 200, y: 30), to: CGPoint(x: 200, y: -50))
        let pages = [page(), page(), page()]
        let inks = [pages[1].id: PKDrawing(strokes: [up])]
        let visiting = PageReach.visitingInk(onto: 0, in: pages) { inks[$0.id] }
        XCTAssertEqual(try XCTUnwrap(visiting.first).renderBounds.maxY, letter.height + 30 + 3, accuracy: 2)
        XCTAssertTrue(PageReach.visitingInk(onto: 2, in: pages) { inks[$0.id] }.isEmpty)
    }

    func testAWhiteboardTakesNoInkFromThePagesBesideIt() {
        let across = line(from: CGPoint(x: 300, y: letter.height - 40), to: CGPoint(x: 300, y: letter.height + 40))
        let pages = [page(), NotebookPage.board(template: .grid, color: .white), page()]
        let inks = [pages[0].id: PKDrawing(strokes: [across])]
        XCTAssertTrue(PageReach.visitingInk(onto: 1, in: pages) { inks[$0.id] }.isEmpty)
        XCTAssertTrue(PageReach.visitingInk(onto: 2, in: pages) { inks[$0.id] }.isEmpty, "the board stands between them")
    }

    func testThePageKeepsWhichWayItsInkReaches() throws {
        XCTAssertNil(PageReach.inkReach(of: PKDrawing(strokes: [line(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 90, y: 90))]), pageSize: letter))
        let down = try XCTUnwrap(PageReach.inkReach(of: PKDrawing(strokes: [line(from: CGPoint(x: 10, y: letter.height - 5), to: CGPoint(x: 10, y: letter.height + 20))]),
                                                    pageSize: letter))
        XCTAssertTrue(down.hasPrefix("d:"))
        let both = try XCTUnwrap(PageReach.inkReach(of: PKDrawing(strokes: [line(from: CGPoint(x: 10, y: -20), to: CGPoint(x: 10, y: letter.height + 20))]),
                                                    pageSize: letter))
        XCTAssertTrue(both.hasPrefix("ud:"))

        var first = page()
        let second = page(), third = page(), fourth = page()
        first.inkReach = down
        let pages = [first, second, third, fourth]
        let frames = PageReach.frames(pages)
        XCTAssertEqual(PageReach.inkNeighbours(of: 1, in: pages, frames: frames, marked: true), [0])
        XCTAssertEqual(PageReach.inkNeighbours(of: 0, in: pages, frames: frames, marked: true), [], "the page after doesn't reach up")
        XCTAssertEqual(PageReach.inkNeighbours(of: 1, in: pages, frames: frames), [0, 2, 3])
        XCTAssertNotEqual(PageReach.shown(second, in: pages).thumbnailKey, second.thumbnailKey, "its thumbnail is drawn again")
        XCTAssertNotNil(PageReach.shown(third, in: pages).reachingInk, "a stroke can run on a page further")
        XCTAssertNil(PageReach.shown(fourth, in: pages).reachingInk, "but not two pages on")
        XCTAssertEqual(PageReach.shown(first, in: pages).thumbnailKey, first.thumbnailKey)
    }

    /// The part of a stroke on the next page is drawn there, under that page's own ink, as an export or thumbnail draws it.
    func testThePartOnTheNextPageIsDrawnThere() {
        let across = line(from: CGPoint(x: 300, y: letter.height - 60), to: CGPoint(x: 300, y: letter.height + 60), width: 12)
        let pages = [page(), page()]
        let inks = [pages[0].id: PKDrawing(strokes: [across]), pages[1].id: PKDrawing()]
        let assets = FileManager.default.temporaryDirectory
        let drawn = PageReach.shownInk(PKDrawing(), of: pages[1], in: pages) { inks[$0.id] }
        XCTAssertEqual(drawn.strokes.count, 1)
        let second = PageRenderer.image(of: pages[1], ink: drawn, assets: assets, width: letter.width)
        let alone = PageRenderer.image(of: pages[1], ink: PKDrawing(), assets: assets, width: letter.width)
        XCTAssertTrue(isInked(second, at: CGPoint(x: 300, y: 30)), "the next page draws the part on it")
        XCTAssertFalse(isInked(second, at: CGPoint(x: 300, y: 100)), "and nothing below it")
        XCTAssertFalse(isInked(alone, at: CGPoint(x: 300, y: 30)))
        let own = line(from: CGPoint(x: 50, y: 50), to: CGPoint(x: 80, y: 50))
        XCTAssertEqual(PageReach.shownInk(PKDrawing(strokes: [own]), of: pages[1], in: pages) { inks[$0.id] }.strokes.last?.renderBounds,
                       own.renderBounds, "its own ink goes over")
    }

    private func isInked(_ image: UIImage, at point: CGPoint) -> Bool {
        var bytes = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let scale = image.scale
        context.translateBy(x: -point.x * scale, y: point.y * scale - image.size.height * scale + 1)
        context.draw(image.cgImage!, in: CGRect(origin: .zero, size: CGSize(width: image.size.width * scale, height: image.size.height * scale)))
        return bytes.prefix(3).contains { $0 < 160 }
    }
}
