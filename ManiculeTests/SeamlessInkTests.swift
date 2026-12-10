import XCTest
import PencilKit
@testable import Manicule

/// Ink runs over the line between two pages as if it weren't there: the page beside a stroke holds it on its canvas,
/// and erasing or moving it there changes the page it belongs to, as one undo step.
@MainActor
final class SeamlessInkTests: XCTestCase {
    private func window() throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 834, height: 1210)
        window.overrideUserInterfaceStyle = .light
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in window.isHidden = true }
        return window
    }

    private func open(in window: UIWindow) async throws -> (NotebookDocument, PageStackController) {
        let root = temporaryRoot(self)
        let paper = PageDefaults(template: .blank, paperColor: .white, pageSize: .letter)
        let manifest = NotebookManifest(title: "Seamless", defaults: paper, pages: (0..<3).map { _ in paper.newPage() })
        try await NotebookPackage(root: root, id: manifest.id).create(manifest)
        let document = try await NotebookDocument.open(manifest.id, root: root)
        let session = EditorSession(document: document)
        let controller = PageStackController(session: session)
        session.canvas = controller
        window.rootViewController = controller
        controller.view.layoutIfNeeded()
        for page in document.pages { _ = await document.ink(page.id) }
        document.undoManager.groupsByEvent = false
        return (document, controller)
    }

    /// What is done in `change` is one undo step, as one touch's changes are in the app.
    private func step(_ document: NotebookDocument, _ change: () -> Void) {
        document.undoManager.beginUndoGrouping()
        change()
        document.undoManager.endUndoGrouping()
    }

    private func line(from a: CGPoint, to b: CGPoint, at date: Date = Date()) -> PKStroke {
        let points = (0...20).map { step -> PKStrokePoint in
            let t = CGFloat(step) / 20
            return PKStrokePoint(location: CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), timeOffset: Double(step) / 60,
                                 size: CGSize(width: 4, height: 4), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }
        return PKStroke(ink: PKInk(.pen, color: .black), path: PKStrokePath(controlPoints: points, creationDate: date))
    }

    /// Waits until `done` holds, for up to five seconds.
    private func until(_ done: () -> Bool) async {
        let start = CACurrentMediaTime()
        while !done(), CACurrentMediaTime() - start < 5 { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func testThePageBelowHoldsAStrokeThatRunsOntoItAndErasingItThereErasesItFromItsPage() async throws {
        let window = try window()
        let (document, controller) = try await open(in: window)
        let first = document.pages[0], second = document.pages[1]
        let height = first.size.height
        // Written on the first page, and on past its foot onto the second.
        let stroke = line(from: CGPoint(x: 200, y: height - 40), to: CGPoint(x: 260, y: height + 50))
        step(document) { XCTAssertTrue(document.updateInk([first.id: PKDrawing(strokes: [stroke])], actionName: "Ink")) }

        let below = try XCTUnwrap(controller.canvas(forPage: 1))
        await until { below.guests.count == 1 }
        XCTAssertEqual(below.guests.count, 1, "the second page's canvas holds the stroke")
        XCTAssertTrue(below.ink.strokes.isEmpty, "but it isn't the second page's ink")
        let guest = try XCTUnwrap(below.guests.first)
        XCTAssertEqual(guest.renderBounds.minY, stroke.renderBounds.minY - height, accuracy: 0.01, "it lies where it runs onto the page")
        XCTAssertEqual(document.loadedInk(second.id)?.strokes.count, 0)

        // The eraser takes it on the second page, as PencilKit does there.
        // Given a drawing, PencilKit tells its delegate at once, as it does when its eraser lifts.
        step(document) { below.drawing = PKDrawing() }
        XCTAssertEqual(document.loadedInk(first.id)?.strokes.count, 0, "the stroke is gone from the page it was written on")
        XCTAssertEqual(document.loadedInk(second.id)?.strokes.count, 0)
        document.undoManager.undo()
        XCTAssertEqual(document.loadedInk(first.id)?.strokes.count, 1, "one undo brings it back")
        await until { below.guests.count == 1 }
        XCTAssertEqual(below.guests.count, 1, "and the second page shows it again")
    }

    func testWhatAnEraserLeavesOfAStrokeOnThePageBelowGoesBackToItsPage() async throws {
        let window = try window()
        let (document, controller) = try await open(in: window)
        let first = document.pages[0]
        let height = first.size.height
        let stroke = line(from: CGPoint(x: 100, y: height - 60), to: CGPoint(x: 100, y: height + 60))
        step(document) { XCTAssertTrue(document.updateInk([first.id: PKDrawing(strokes: [stroke])], actionName: "Ink")) }
        let below = try XCTUnwrap(controller.canvas(forPage: 1))
        await until { below.guests.count == 1 }
        let guest = try XCTUnwrap(below.guests.first)

        // A pixel eraser leaves the top part: the same stroke, cut short.
        let kept = Array(guest.path.prefix(12))
        let cut = PKStroke(ink: guest.ink, path: PKStrokePath(controlPoints: kept, creationDate: guest.path.creationDate),
                           transform: guest.transform, mask: nil, randomSeed: guest.randomSeed)
        step(document) { below.drawing = PKDrawing(strokes: [cut]) }

        let back = try XCTUnwrap(document.loadedInk(first.id)?.strokes.first)
        XCTAssertEqual(document.loadedInk(first.id)?.strokes.count, 1)
        XCTAssertEqual(back.path.count, 12, "the first page keeps what was left of it")
        XCTAssertEqual(back.renderBounds.minY, stroke.renderBounds.minY, accuracy: 0.01, "where it was on that page")
        XCTAssertLessThan(back.renderBounds.maxY, stroke.renderBounds.maxY)
        XCTAssertTrue(below.ink.strokes.isEmpty, "the second page took none of it")
    }

    func testAStrokeDrawnOnThePageBelowIsThatPagesOwn() async throws {
        let window = try window()
        let (document, controller) = try await open(in: window)
        let first = document.pages[0], second = document.pages[1]
        let height = first.size.height
        step(document) {
            XCTAssertTrue(document.updateInk([first.id: PKDrawing(strokes: [line(from: CGPoint(x: 300, y: height - 30), to: CGPoint(x: 320, y: height + 30))])],
                                             actionName: "Ink"))
        }
        let below = try XCTUnwrap(controller.canvas(forPage: 1))
        await until { below.guests.count == 1 }

        let drawn = line(from: CGPoint(x: 50, y: 50), to: CGPoint(x: 150, y: 80), at: Date().addingTimeInterval(5))
        step(document) { below.drawing = PKDrawing(strokes: below.drawing.strokes + [drawn]) }

        XCTAssertEqual(document.loadedInk(second.id)?.strokes.count, 1, "the new stroke is the second page's")
        XCTAssertEqual(document.loadedInk(first.id)?.strokes.count, 1, "and the first page's stroke is still only the first page's")
        XCTAssertEqual(below.ink.strokes.count, 1)
        XCTAssertEqual(below.guests.count, 1)
    }

    func testOnlyInkNearThePageIsHeldAndNeverAWhiteboardsOrAPagesFarAway() {
        let paper = PageDefaults(template: .blank, paperColor: .white, pageSize: .letter)
        var pages = (0..<4).map { _ in paper.newPage() }
        pages[3] = NotebookPage.board(template: .grid, color: .white)
        let height = pages[0].size.height
        let near = line(from: CGPoint(x: 100, y: height - 100), to: CGPoint(x: 120, y: height - 80))
        let far = line(from: CGPoint(x: 100, y: 40), to: CGPoint(x: 120, y: 60))
        let ink: [UUID: PKDrawing] = [pages[0].id: PKDrawing(strokes: [near, far]), pages[3].id: PKDrawing(strokes: [near])]
        let found = PageReach.nearInk(onto: 1, in: pages) { ink[$0.id] }
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.page, pages[0].id)
        XCTAssertEqual(found.first?.strokes.count, 1, "only the stroke near the line, not one at the top of the page")
        XCTAssertEqual(found.first?.shift.dy ?? 0, -height, accuracy: 0.01)
        XCTAssertTrue(PageReach.nearInk(onto: 3, in: pages) { ink[$0.id] }.isEmpty, "a whiteboard holds no other page's ink")
    }

    func testStrokesGivenBackTakeThePlaceOfTheOnesTheyCameFrom() {
        let date = Date()
        let a = line(from: .zero, to: CGPoint(x: 10, y: 10), at: date)
        let b = line(from: .zero, to: CGPoint(x: 20, y: 0), at: date.addingTimeInterval(1))
        let c = line(from: .zero, to: CGPoint(x: 0, y: 30), at: date.addingTimeInterval(2))
        let cut = PKStroke(ink: b.ink, path: PKStrokePath(controlPoints: Array(b.path.prefix(5)), creationDate: b.path.creationDate),
                           transform: b.transform, mask: nil, randomSeed: b.randomSeed)
        let result = PageStackController.replacing([b], with: [cut], in: [a, b, c]).strokes
        XCTAssertEqual(result.map(\.path.count), [21, 5, 21], "the cut stroke stands where the whole one stood")
        XCTAssertEqual(PageStackController.replacing([b], with: [], in: [a, b, c]).strokes.count, 2)
    }

    func testAStrokeBeingDrawnIsMirroredOnlyOnceItLeavesThePage() throws {
        let size = CGSize(width: 612, height: 792)
        func sample(_ y: CGFloat, _ t: TimeInterval) -> StrokeMirror.Sample {
            StrokeMirror.Sample(location: CGPoint(x: 100, y: y), time: t, force: 1, azimuth: 0, altitude: .pi / 2)
        }
        let inside = [sample(700, 0), sample(780, 0.1)]
        XCTAssertFalse(StrokeMirror.leavesPage(inside, size: size, width: 4))
        XCTAssertTrue(StrokeMirror.leavesPage(inside + [sample(820, 0.2)], size: size, width: 4))
        let tool = PKInkingTool(.pen, color: .red, width: 4)
        let stroke = try XCTUnwrap(StrokeMirror.stroke(along: inside + [sample(820, 0.2)], tool: tool))
        XCTAssertEqual(stroke.path.count, 3)
        XCTAssertGreaterThan(stroke.renderBounds.maxY, size.height)
    }
}
