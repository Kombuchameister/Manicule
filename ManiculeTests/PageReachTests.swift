import XCTest
import PencilKit
@testable import Manicule

/// The pages read as one sheet: an item reaching past its page's edge lies on the page beside it too, belongs to the
/// page its middle is on, and is drawn on both, in the editor, in thumbnails and in exports.
@MainActor
final class PageReachTests: XCTestCase {
    private let letter = PageSize.letter.points

    private func page(_ items: [PageItem] = [], size: CGSize? = nil) -> NotebookPage {
        var page = NotebookPage.template(.blank, color: .white, size: .letter)
        if let size { page.size = size }
        page.items = items
        return page
    }

    private func tape(at center: CGPoint, size: CGSize = CGSize(width: 200, height: 120), rotation: CGFloat = 0) -> PageItem {
        PageItem(content: .tape(.rose), center: center, size: size, rotation: rotation)
    }

    func testAnItemReachingPastTheFootOfItsPageLiesOnTheNextOneAtTheSamePlace() throws {
        let item = tape(at: CGPoint(x: 300, y: letter.height - 20))
        let pages = [page([item]), page()]
        XCTAssertTrue(PageReach.visitors(onto: 0, in: pages).isEmpty, "a page never visits itself")
        let visitor = try XCTUnwrap(PageReach.visitors(onto: 1, in: pages).first)
        XCTAssertEqual(visitor.owner, pages[0].id)
        XCTAssertEqual(visitor.item.id, item.id)
        XCTAssertEqual(visitor.item.center, CGPoint(x: 300, y: -20), "the page meets the next with nothing between them")
        XCTAssertEqual(visitor.item.size, item.size)
    }

    func testAnItemReachingAboveTheTopOfItsPageLiesOnThePageBefore() throws {
        let item = tape(at: CGPoint(x: 100, y: 30))
        let pages = [page(), page([item]), page()]
        let visitor = try XCTUnwrap(PageReach.visitors(onto: 0, in: pages).first)
        XCTAssertEqual(visitor.owner, pages[1].id)
        XCTAssertEqual(visitor.item.center, CGPoint(x: 100, y: letter.height + 30))
        XCTAssertTrue(PageReach.visitors(onto: 2, in: pages).isEmpty, "it doesn't reach the page after")
    }

    func testAnItemOnItsPageOrOnlyPastItsSideVisitsNoOtherPage() {
        let inside = tape(at: CGPoint(x: 300, y: 400)), pastTheSide = tape(at: CGPoint(x: letter.width - 10, y: 400))
        let pages = [page([inside, pastTheSide]), page()]
        XCTAssertTrue(PageReach.visitors(onto: 1, in: pages).isEmpty)
        XCTAssertFalse(inside.overhangs(letter))
        XCTAssertTrue(pastTheSide.overhangs(letter))
        XCTAssertTrue(tape(at: CGPoint(x: 300, y: letter.height - 20)).overhangs(letter))
        XCTAssertFalse(tape(at: CGPoint(x: 300, y: letter.height - 60)).overhangs(letter), "touching the edge is not past it")
    }

    func testATurnedItemReachesAsFarAsItsCorners() {
        // 200 by 20, turned a quarter: 200 high, so its middle 90 above the foot puts 10 on the next page.
        let turned = tape(at: CGPoint(x: 300, y: letter.height - 90), size: CGSize(width: 200, height: 20), rotation: .pi / 2)
        XCTAssertEqual(turned.boundingBox.height, 200, accuracy: 0.001)
        XCTAssertEqual(turned.boundingBox.width, 20, accuracy: 0.001)
        XCTAssertEqual(PageReach.visitors(onto: 1, in: [page([turned]), page()]).count, 1)
        let upright = tape(at: CGPoint(x: 300, y: letter.height - 90), size: CGSize(width: 200, height: 20))
        XCTAssertTrue(PageReach.visitors(onto: 1, in: [page([upright]), page()]).isEmpty)
    }

    func testATallItemReachesEveryPageItCovers() {
        // Two pages high, its middle just above its page's foot: 10 points of it on the page above, nearly all of the next.
        let tall = tape(at: CGPoint(x: 300, y: letter.height - 10), size: CGSize(width: 100, height: letter.height * 2))
        let pages = [page(), page(), page([tall]), page(), page()]
        XCTAssertEqual(PageReach.visitors(onto: 1, in: pages).count, 1)
        XCTAssertEqual(PageReach.visitors(onto: 3, in: pages).count, 1)
        XCTAssertTrue(PageReach.visitors(onto: 0, in: pages).isEmpty)
        XCTAssertTrue(PageReach.visitors(onto: 4, in: pages).isEmpty)
    }

    /// Pages of different widths are centred on one another, as the editor stacks them.
    func testANarrowerPageIsCentredUnderAWiderOne() throws {
        let wide = CGSize(width: 800, height: 600), narrow = CGSize(width: 600, height: 600)
        let item = tape(at: CGPoint(x: 400, y: 590))
        let pages = [page([item], size: wide), page(size: narrow)]
        let visitor = try XCTUnwrap(PageReach.visitors(onto: 1, in: pages).first)
        XCTAssertEqual(visitor.item.center, CGPoint(x: 300, y: -10))
        let frames = PageReach.frames(pages)
        XCTAssertEqual(frames[1].minY, frames[0].maxY, "pages meet")
        XCTAssertEqual(frames[1].midX, frames[0].midX)
    }

    func testAWhiteboardTakesNothingFromThePagesBesideItAndGivesThemNothing() {
        var board = NotebookPage.board(template: .grid, color: .white)
        board.items = [tape(at: CGPoint(x: 100, y: Whiteboard.size.height - 5))]
        let reaching = tape(at: CGPoint(x: 300, y: letter.height - 20))
        let pages = [page([reaching]), board, page()]
        XCTAssertTrue(PageReach.visitors(onto: 1, in: pages).isEmpty)
        XCTAssertTrue(PageReach.visitors(onto: 2, in: pages).isEmpty, "the board stands between them")
        XCTAssertTrue(PageReach.visitors(onto: 0, in: pages).isEmpty)
    }

    func testAPageIsShownWithItsOwnItemsOverTheOnesReachingOntoIt() throws {
        let reaching = tape(at: CGPoint(x: 300, y: letter.height - 20))
        let own = PageItem(content: .sticker("star"), center: CGPoint(x: 300, y: 100), size: CGSize(width: 40, height: 40))
        let pages = [page([reaching]), page([own])]
        let shown = PageReach.shown(pages[1], in: pages)
        XCTAssertEqual(shown.id, pages[1].id)
        XCTAssertEqual(shown.items.map(\.id), [reaching.id, own.id], "back to front")
        XCTAssertNotEqual(shown.thumbnailKey, pages[1].thumbnailKey, "a thumbnail is made again when what reaches onto the page changes")
        XCTAssertEqual(PageReach.shown(pages[0], in: pages), pages[0], "nothing reaches onto the first page")
        let stranger = page()
        XCTAssertEqual(PageReach.shown(stranger, in: pages), stranger)
    }

    /// The part reaching onto the next page is drawn there, as an export or a thumbnail draws the page.
    func testThePartReachingOntoTheNextPageIsDrawnThere() throws {
        let item = tape(at: CGPoint(x: 300, y: letter.height - 20), size: CGSize(width: 200, height: 120))
        let pages = [page([item]), page()]
        let assets = FileManager.default.temporaryDirectory
        let width = letter.width
        let first = PageRenderer.image(of: PageReach.shown(pages[0], in: pages), ink: PKDrawing(), assets: assets, width: width)
        let second = PageRenderer.image(of: PageReach.shown(pages[1], in: pages), ink: PKDrawing(), assets: assets, width: width)
        let alone = PageRenderer.image(of: pages[1], ink: PKDrawing(), assets: assets, width: width)
        XCTAssertTrue(isTinted(first, at: CGPoint(x: 300, y: letter.height - 30)), "its own page draws it")
        XCTAssertTrue(isTinted(second, at: CGPoint(x: 300, y: 20)), "the next page draws the part on it")
        XCTAssertFalse(isTinted(second, at: CGPoint(x: 300, y: 60)), "and nothing below it")
        XCTAssertFalse(isTinted(alone, at: CGPoint(x: 300, y: 20)), "drawn without the notebook, the page is as it was")
    }

    /// An item dropped across the line between two pages belongs to the page its middle is over, and shows on the other.
    func testAnItemDroppedAcrossTheLineBelongsToThePageItsMiddleIsOver() throws {
        let first = page(), second = page()
        let frames = PageReach.frames([first, second])
        var item = tape(at: CGPoint(x: 300, y: letter.height + 40))
        let (target, moved) = try XCTUnwrap(PageStackController.landing(of: item, from: first.id,
                                                                        frames: [first.id: frames[0], second.id: frames[1]]))
        XCTAssertEqual(target, second.id)
        XCTAssertEqual(moved.center, CGPoint(x: 300, y: 40))
        let pages = [first, page([moved])].enumerated().map { index, page in
            var page = page
            page.id = index == 0 ? first.id : second.id
            return page
        }
        XCTAssertEqual(PageReach.visitors(onto: 0, in: pages).first?.item.center, CGPoint(x: 300, y: letter.height + 40),
                       "the part above the line still shows on the page it came from")
        item.center = CGPoint(x: 300, y: letter.height - 40)
        XCTAssertEqual(PageStackController.landing(of: item, from: first.id, frames: [first.id: frames[0], second.id: frames[1]])?.0, first.id)
    }

    private func makeDocument(_ pages: [NotebookPage]) async throws -> NotebookDocument {
        let root = temporaryRoot(self)
        let manifest = NotebookManifest(title: "Flow", defaults: PageDefaults(template: .blank, paperColor: .white, pageSize: .letter), pages: pages)
        try await NotebookPackage(root: root, id: manifest.id).create(manifest)
        return try await NotebookDocument.open(manifest.id, root: root)
    }

    func testMovingAnItemToAnotherPageIsOneUndoStep() async throws {
        let item = tape(at: CGPoint(x: 300, y: letter.height - 10))
        var moved = item
        moved.center = CGPoint(x: 300, y: 30)
        let document = try await makeDocument([page([item]), page()])
        let from = document.pages[0].id, to = document.pages[1].id
        document.undoManager.groupsByEvent = false
        document.moveItem(item.id, from: from, to: to, as: moved)
        XCTAssertTrue(document.pages[0].items.isEmpty)
        XCTAssertEqual(document.pages[1].items.map(\.center), [moved.center])
        XCTAssertEqual(document.undoManager.undoActionName, "Move to Another Page")
        document.undoManager.undo()
        XCTAssertEqual(document.pages[0].items.map(\.center), [item.center], "one undo puts it back")
        XCTAssertTrue(document.pages[1].items.isEmpty, "and takes it off the other page")
        XCTAssertFalse(document.undoManager.canUndo)
        document.undoManager.redo()
        XCTAssertTrue(document.pages[0].items.isEmpty)
        XCTAssertEqual(document.pages[1].items.map(\.center), [moved.center])
        let saved = await document.flush()
        XCTAssertTrue(saved)
        let reopened = try await document.package.readManifest().manifest
        XCTAssertTrue(reopened.pages[0].items.isEmpty)
        XCTAssertEqual(reopened.pages[1].items.map(\.center), [moved.center], "saved once, on the page it went to")
    }

    func testInkReachingPastPageEdgeShowsOnNeighborAndExportWithoutMutatingSavedInk() async throws {
        let p0 = page(), p1 = page(), p2 = page()
        let crossingDown = stroke(from: CGPoint(x: 300, y: letter.height - 30), to: CGPoint(x: 300, y: letter.height + 50))
        let crossingUp = stroke(from: CGPoint(x: 200, y: 20), to: CGPoint(x: 200, y: -40))
        let farInside = stroke(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 180, y: 100))

        let pages = [p0, p1, p2]
        let drawings: [Int: PKDrawing] = [
            0: PKDrawing(strokes: [crossingDown, farInside]),
            1: PKDrawing(),
            2: PKDrawing(strokes: [crossingUp]),
        ]

        let shown1 = PageReach.ink(for: 1, in: pages, own: drawings[1] ?? PKDrawing()) { drawings[$0] }
        XCTAssertEqual(shown1.strokes.count, 2, "overhanging strokes from both immediate neighbours reach onto page 1")
        XCTAssertLessThan(shown1.strokes[0].renderBounds.minY, -25)
        XCTAssertGreaterThan(shown1.strokes[1].renderBounds.maxY, letter.height + 15)

        // Non-overhanging strokes leave an adjacent empty page untouched.
        let nonOverhanging = PageReach.ink(for: 1, in: pages, own: PKDrawing()) { $0 == 0 ? PKDrawing(strokes: [farInside]) : nil }
        XCTAssertTrue(nonOverhanging.strokes.isEmpty)

        // Whiteboards never send or receive overhanging ink.
        let board = NotebookPage.board(template: .grid, color: .white)
        let boardPages = [p0, board, p2]
        XCTAssertTrue(PageReach.ink(for: 1, in: boardPages, own: PKDrawing()) { $0 == 0 ? PKDrawing(strokes: [crossingDown]) : nil }.strokes.isEmpty)
        XCTAssertTrue(PageReach.ink(for: 0, in: boardPages, own: PKDrawing()) { $0 == 1 ? PKDrawing(strokes: [crossingUp]) : nil }.strokes.isEmpty)

        // PDF and PNG export render overhanging ink onto page 1 while keeping page 1's own saved ink empty.
        let root = temporaryRoot(self)
        let manifest = NotebookManifest(title: "CrossingExport",
                                        defaults: PageDefaults(template: .blank, paperColor: .white, pageSize: .letter),
                                        pages: [p0, p1])
        let package = NotebookPackage(root: root, id: manifest.id)
        try await package.create(manifest)
        _ = try await package.write(SaveSnapshot(manifest: manifest, ink: [p0.id: PKDrawing(strokes: [crossingDown])]))
        let input = NotebookExporter.Input(title: manifest.title, pages: manifest.pages, inMemoryInk: [:], package: package)

        let pngURLs = try await NotebookExporter.exportImages(input) { _ in }
        XCTAssertEqual(pngURLs.count, 2)
        let page1Image = try XCTUnwrap(UIImage(contentsOfFile: pngURLs[1].path))
        let pngFactor = page1Image.size.width / letter.width
        XCTAssertTrue(isTinted(page1Image, at: CGPoint(x: 300 * pngFactor, y: 20 * pngFactor)), "PNG export draws overhanging tail on page 1")
        XCTAssertFalse(isTinted(page1Image, at: CGPoint(x: 300 * pngFactor, y: 200 * pngFactor)), "rest of page 1 stays blank")

        let pdfURL = try await NotebookExporter.export(input, options: .init(searchable: false)) { _ in }
        let pdf = try XCTUnwrap(CGPDFDocument(pdfURL as CFURL))
        XCTAssertEqual(pdf.numberOfPages, 2)
        let pdfPage1 = try XCTUnwrap(pdf.page(at: 2))
        let pdfImage = UIGraphicsImageRenderer(size: letter).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: letter))
            PageRenderer.drawPDFPage(pdfPage1, in: context.cgContext, size: letter)
        }
        XCTAssertTrue(isTinted(pdfImage, at: CGPoint(x: 300, y: 20)), "PDF export draws overhanging tail on page 1")
        guard case .empty = await package.readInk(p1.id) else {
            return XCTFail("page 1's saved ink must stay empty")
        }
    }

    func testSelectedPageExportUsesUnsavedNeighborInkAcrossDrawAndErase() async throws {
        let document = try await makeDocument([page(), page()])
        let p0 = document.pages[0], p1 = document.pages[1]
        let crossingDown = stroke(from: CGPoint(x: 300, y: letter.height - 30), to: CGPoint(x: 300, y: letter.height + 50))

        func assertPage1Export(hasTail: Bool, input: NotebookExporter.Input, label: String) async throws {
            let pngURLs = try await NotebookExporter.exportImages(input) { _ in }
            addTeardownBlock { try? FileManager.default.removeItem(at: pngURLs[0].deletingLastPathComponent()) }
            XCTAssertEqual(pngURLs.count, 1)
            let png = try XCTUnwrap(UIImage(contentsOfFile: pngURLs[0].path))
            let factor = png.size.width / letter.width
            XCTAssertEqual(isTinted(png, at: CGPoint(x: 300 * factor, y: 20 * factor)), hasTail, "PNG (\(label))")

            let pdfURL = try await NotebookExporter.export(input, options: .init(searchable: false)) { _ in }
            addTeardownBlock { try? FileManager.default.removeItem(at: pdfURL.deletingLastPathComponent()) }
            let pdf = try XCTUnwrap(CGPDFDocument(pdfURL as CFURL))
            XCTAssertEqual(pdf.numberOfPages, 1)
            let pdfPage = try XCTUnwrap(pdf.page(at: 1))
            let pdfImage = UIGraphicsImageRenderer(size: letter).image { context in
                UIColor.white.setFill()
                context.fill(CGRect(origin: .zero, size: letter))
                PageRenderer.drawPDFPage(pdfPage, in: context.cgContext, size: letter)
            }
            XCTAssertEqual(isTinted(pdfImage, at: CGPoint(x: 300, y: 20)), hasTail, "PDF (\(label))")

            let svgURLs = try await NotebookExporter.exportSVG(input) { _ in }
            addTeardownBlock { try? FileManager.default.removeItem(at: svgURLs[0].deletingLastPathComponent()) }
            XCTAssertEqual(svgURLs.count, 1)
            let svg = try String(contentsOf: svgURLs[0], encoding: .utf8)
            let hasInkGroup = svg.contains("<g id=\"ink\"") && svg.contains("<path ")
            XCTAssertEqual(hasInkGroup, hasTail, "SVG (\(label))")
        }

        // Unsaved crossing stroke on page 0 must appear when exporting only page 1.
        document.canvasDidChangeInk(p0.id, to: PKDrawing(strokes: [crossingDown]))
        XCTAssertTrue(document.hasUnsavedInk(p0.id))
        try await assertPage1Export(hasTail: true, input: NotebookExporter.Input(document: document, pages: [p1]), label: "unsaved draw init(pages:)")
        try await assertPage1Export(hasTail: true, input: NotebookExporter.Input(document: document).narrowed(to: 1...1), label: "unsaved draw narrowed")

        // Save the crossing stroke, then erase it in memory without saving: exporting only page 1 must omit it.
        let flushed = await document.flush()
        XCTAssertTrue(flushed)
        document.canvasDidChangeInk(p0.id, to: PKDrawing())
        XCTAssertTrue(document.hasUnsavedInk(p0.id))
        try await assertPage1Export(hasTail: false, input: NotebookExporter.Input(document: document, pages: [p1]), label: "unsaved erase init(pages:)")
        try await assertPage1Export(hasTail: false, input: NotebookExporter.Input(document: document).narrowed(to: 1...1), label: "unsaved erase narrowed")
    }

    private func stroke(from a: CGPoint, to b: CGPoint) -> PKStroke {
        let points = (0...10).map { i in
            let t = CGFloat(i) / 10
            return PKStrokePoint(location: CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t),
                                 timeOffset: TimeInterval(i) * 0.01, size: CGSize(width: 10, height: 10),
                                 opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }
        return PKStroke(ink: PKInk(.pen, color: .black), path: PKStrokePath(controlPoints: points, creationDate: Date(timeIntervalSinceReferenceDate: 1)))
    }

    private func isTinted(_ image: UIImage, at point: CGPoint) -> Bool {
        var bytes = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let scale = image.scale
        context.translateBy(x: -point.x * scale, y: point.y * scale - image.size.height * scale + 1)
        context.draw(image.cgImage!, in: CGRect(origin: .zero, size: CGSize(width: image.size.width * scale, height: image.size.height * scale)))
        return bytes.prefix(3).contains { $0 < 235 }
    }
}
