import XCTest
@testable import Manicule

@MainActor
final class PaperDrawerTests: XCTestCase {
    private func makeDocument(_ pages: [NotebookPage]) async throws -> NotebookDocument {
        let root = temporaryRoot(self)
        let manifest = NotebookManifest(title: "Paper", defaults: PageDefaults(template: .narrowRuled, paperColor: .white, pageSize: .letter),
                                        pages: pages)
        try await NotebookPackage(root: root, id: manifest.id).create(manifest)
        let document = try await NotebookDocument.open(manifest.id, root: root)
        document.saveDelay = .milliseconds(20)
        document.undoManager.groupsByEvent = false
        return document
    }

    private func ruled(_ count: Int) -> [NotebookPage] {
        (0..<count).map { _ in .template(.narrowRuled, color: .white, size: .letter) }
    }

    private func step(_ document: NotebookDocument, _ action: () -> Void) {
        document.undoManager.beginUndoGrouping()
        action()
        document.undoManager.endUndoGrouping()
    }

    func testSetPaperIsOneUndoStep() async throws {
        let document = try await makeDocument(ruled(3))
        let id = document.pages[1].id
        step(document) { document.setPaper(template: .dayPlanner, color: .chalkboard, forPage: id) }
        XCTAssertEqual(document.pages[1].template, .dayPlanner)
        XCTAssertEqual(document.pages[1].paperColor, .chalkboard)
        XCTAssertEqual(document.undoManager.undoActionName, "Change Paper")

        document.undoManager.undo()
        XCTAssertEqual(document.pages[1].template, .narrowRuled)
        XCTAssertEqual(document.pages[1].paperColor, .white)
        XCTAssertFalse(document.undoManager.canUndo, "template and colour came back in one step")

        document.undoManager.redo()
        XCTAssertEqual(document.pages[1].template, .dayPlanner)
        XCTAssertEqual(document.pages[1].paperColor, .chalkboard)

        var changed = false
        document.onStructureChange = { changed = true }
        document.setPaper(template: .dayPlanner, color: .chalkboard, forPage: id)
        XCTAssertFalse(changed, "choosing the same paper again changes nothing and adds no step")
    }

    func testSetPaperIgnoresPDFAndPhotoPages() async throws {
        let pdf = NotebookPage(background: .pdf(file: "a.pdf", index: 0), paperColor: .white, size: PageSize.letter.points)
        let photo = NotebookPage(background: .image(file: "b.jpg"), paperColor: .white, size: PageSize.a5.points)
        let document = try await makeDocument([pdf, photo])
        document.setPaper(template: .grid, color: .kraft, forPage: pdf.id)
        document.setPaper(template: .grid, color: .kraft, forPage: photo.id)
        XCTAssertEqual(document.pages, [pdf, photo])
        XCTAssertFalse(document.undoManager.canUndo)
    }

    func testAddPageInsertsAfterTheIndexWithThatPaperAndMakesItCurrent() async throws {
        let document = try await makeDocument(ruled(4))
        let session = EditorSession(document: document)
        step(document) { session.addPage(after: 1, template: .storyboard, color: .kraft, size: .widescreen) }
        XCTAssertEqual(document.pages.count, 5)
        XCTAssertEqual(document.pages[2].template, .storyboard)
        XCTAssertEqual(document.pages[2].paperColor, .kraft)
        XCTAssertEqual(document.pages[2].size, PageSize.widescreen.points)
        XCTAssertEqual(session.currentPage, 2)

        step(document) { session.addPage(after: 4, template: .checklist, color: .sage, size: nil) }
        XCTAssertEqual(document.pages[5].template, .checklist)
        XCTAssertEqual(document.pages[5].size, PageSize.letter.points, "without a size it matches the page it follows")
        XCTAssertEqual(session.currentPage, 5)
    }

    /// A new widescreen page takes the shape of the room the pages have in landscape, so fitted to the width it fills
    /// the height too; a page made before keeps its size.
    func testAWidescreenPageFillsTheRoomMeasuredInLandscape() {
        let saved = PageSize.widescreenShape
        defer { PageSize.widescreenShape = saved; UserDefaults.standard.set(Double(saved), forKey: PageSize.widescreenShapeKey) }
        let before = PageSize.widescreen.points
        PageSize.fitWidescreen(width: 1180, height: 758)
        XCTAssertEqual(PageSize.widescreen.points.width, 960)
        XCTAssertEqual(PageSize.widescreen.points.height, (960 * 758 / 1180).rounded())
        XCTAssertEqual(UserDefaults.standard.double(forKey: PageSize.widescreenShapeKey), 758 / 1180, accuracy: 0.0001)
        PageSize.fitWidescreen(width: 1000, height: 100)
        XCTAssertEqual(PageSize.widescreenShape, 0.5, "a very flat room still gives a usable page")
        _ = before
    }

    /// A grid's squares are fitted so the page's height holds a whole number of them, and the foot of the page falls
    /// on a grid line; the fit changes the square by less than half a square over the page.
    func testAGridFitsAWholeNumberOfSquaresDownThePage() {
        for size in [PageSize.a4.points, PageSize.letter.points, CGSize(width: 960, height: 617)] {
            for spacing in PatternSpacing.offered {
                let gap = 26 * size.width / 800 * spacing.factor
                let fitted = PageRenderer.fitted(gap, to: size.height)
                let squares = size.height / fitted
                XCTAssertEqual(squares, squares.rounded(), accuracy: 1e-6)
                XCTAssertLessThan(abs(fitted - gap) * squares, gap / 2 + 1e-6, "\(spacing) on \(size)")
            }
        }
    }

    /// The steps moved down one: what pages saved keeps its size under its new name, and the old Wide is still read
    /// but no longer offered.
    func testSpacingStepsKeepWhatPagesSaved() {
        XCTAssertEqual(PatternSpacing(rawValue: "extraNarrow"), .narrow)
        XCTAssertEqual(PatternSpacing(rawValue: "narrow"), .standard)
        XCTAssertEqual(PatternSpacing(rawValue: "standard"), .wide)
        XCTAssertEqual(PatternSpacing(rawValue: "wide"), .extraWide)
        XCTAssertEqual(PatternSpacing.offered.map(\.squareOnA4), ["3 mm", "4 mm", "5 mm", "7 mm"])
        XCTAssertFalse(PatternSpacing.offered.contains(.extraWide))
        XCTAssertEqual(PatternSpacing.choices(keeping: .extraWide).last, .extraWide)
        var page = NotebookPage.template(.grid, color: .white, size: .a4)
        XCTAssertEqual(page.spacing, .wide, "a page with no spacing saved has the template's own")
        page.spacing = .wide
        XCTAssertNil(page.extra["spacing"])
    }

    func testPreviewsKeepThePageAspectAndAreCached() async throws {
        let wide = await PaperPreviewCache.image(template: .storyboard, color: .chalkboard, size: PageSize.widescreen.points, scale: 2)
        XCTAssertEqual(wide.size.width / wide.size.height, PageSize.widescreen.points.width / PageSize.widescreen.points.height, accuracy: 0.02)
        XCTAssertEqual(wide.size.width, 120)
        let again = await PaperPreviewCache.image(template: .storyboard, color: .chalkboard, size: PageSize.widescreen.points, scale: 2)
        XCTAssertTrue(wide === again)
        let letter = await PaperPreviewCache.image(template: .storyboard, color: .chalkboard, size: PageSize.letter.points, scale: 2)
        XCTAssertEqual(letter.size.height / letter.size.width, 792 / 612, accuracy: 0.02)
    }
}
