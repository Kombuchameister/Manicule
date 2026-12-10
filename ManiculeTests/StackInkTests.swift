import XCTest
import PencilKit
@testable import Manicule

final class StackInkTests: XCTestCase {
    private func makeStroke(points: [CGPoint], date: Date = Date(timeIntervalSinceReferenceDate: 100), seed: UInt32 = 1,
                            color: UIColor = .black, mask: UIBezierPath? = nil) -> PKStroke {
        let ink = PKInk(.pen, color: color)
        let controlPoints = points.enumerated().map { index, point in
            PKStrokePoint(location: point, timeOffset: TimeInterval(index) * 0.01, size: CGSize(width: 4, height: 4),
                          opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }
        let path = PKStrokePath(controlPoints: controlPoints, creationDate: date)
        return PKStroke(ink: ink, path: path, transform: .identity, mask: mask, randomSeed: seed)
    }

    private func twoPageFrames() -> (p1: UUID, p2: UUID, frames: [UUID: CGRect]) {
        let p1 = UUID(), p2 = UUID()
        let f1 = CGRect(x: 16, y: 16, width: 612, height: 792)
        let f2 = CGRect(x: 16, y: 808, width: 612, height: 792)
        return (p1, p2, [p1: f1, p2: f2])
    }

    func testChunkOriginAndWindowPlacement() {
        XCTAssertEqual(StackInk.chunkOrigin(current: 0, windowTop: 16, windowBottom: 2400), 0)
        // Rebase when scrolling deep into a 300-page PDF
        let rebased = StackInk.chunkOrigin(current: 0, windowTop: 50_000, windowBottom: 52_400)
        XCTAssertEqual(rebased, 42_000)
        // Scrolling slightly within the rebased chunk keeps the same origin (hysteresis)
        XCTAssertEqual(StackInk.chunkOrigin(current: rebased, windowTop: 55_000, windowBottom: 57_400), rebased)
        XCTAssertEqual(StackInk.chunkOrigin(current: rebased, windowTop: 43_000, windowBottom: 45_400), rebased)

        // Verify stroke coordinate alignment: frame.minY + (canvasY * scale - offset.y) == stackY * scale
        let scale: CGFloat = 2.5
        let viewport = CGRect(x: 100, y: 50_500 * scale, width: 800, height: 1000)
        let stackSize = CGSize(width: 644, height: 240_000)
        let placed = StackInk.windowPlacement(viewport: viewport, stackSize: stackSize, originY: rebased, scale: scale, displayScale: 2)
        let stackY: CGFloat = 50_700
        let canvasY = stackY - rebased
        let screenY = placed.frame.minY + (canvasY * scale - placed.offset.y)
        XCTAssertEqual(screenY, stackY * scale, accuracy: 0.001)
        XCTAssertLessThanOrEqual(placed.contentSize.height, (StackInk.chunkSpan + StackInk.chunkMargin) * scale + 0.001)
    }

    func testStrokeCrossingDownFromPage1ToPage2BelongsToPage1() {
        let (p1, p2, frames) = twoPageFrames()
        let existing1 = makeStroke(points: [CGPoint(x: 100, y: 100), CGPoint(x: 150, y: 100)], date: Date(timeIntervalSinceReferenceDate: 1), seed: 1)
        let existing2 = makeStroke(points: [CGPoint(x: 100, y: 200), CGPoint(x: 150, y: 200)], date: Date(timeIntervalSinceReferenceDate: 2), seed: 2)
        var projection = StackInkProjection()
        let initial = projection.project([p1: PKDrawing(strokes: [existing1]), p2: PKDrawing(strokes: [existing2])],
                                         order: [p1, p2], frames: frames, originY: 0)
        XCTAssertEqual(initial.strokes.count, 2)

        // Draw a stroke starting near the bottom of page 1 (stack y = 780) crossing onto page 2 (stack y = 850)
        let crossing = makeStroke(points: [CGPoint(x: 116, y: 780), CGPoint(x: 116, y: 850)],
                                  date: Date(timeIntervalSinceReferenceDate: 3), seed: 3)
        let after = PKDrawing(strokes: initial.strokes + [crossing])
        let result = projection.commit(after, loadedPages: [p1: PKDrawing(strokes: [existing1]), p2: PKDrawing(strokes: [existing2])])

        XCTAssertEqual(result.addedStroke?.pageID, p1)
        XCTAssertEqual(Array(result.changedPages.keys), [p1], "only the starting page is dirtied")
        let savedP1 = try! XCTUnwrap(result.changedPages[p1])
        XCTAssertEqual(savedP1.strokes.count, 2)
        // Stored in page 1 local coordinates (frame1.origin = (16, 16)): y goes from 764 to 834 (> 792)
        let savedCrossing = savedP1.strokes[1]
        let first = savedCrossing.path[0].location.applying(savedCrossing.transform)
        let last = savedCrossing.path[1].location.applying(savedCrossing.transform)
        XCTAssertEqual(first.x, 100, accuracy: 0.01)
        XCTAssertEqual(first.y, 764, accuracy: 0.01)
        XCTAssertEqual(last.y, 834, accuracy: 0.01)
    }

    func testStrokeCrossingUpFromPage2ToPage1BelongsToPage2() {
        let (p1, p2, frames) = twoPageFrames()
        var projection = StackInkProjection()
        let initial = projection.project([p1: PKDrawing(), p2: PKDrawing()], order: [p1, p2], frames: frames, originY: 0)

        let crossingUp = makeStroke(points: [CGPoint(x: 116, y: 830), CGPoint(x: 116, y: 770)],
                                    date: Date(timeIntervalSinceReferenceDate: 10), seed: 10)
        let result = projection.commit(PKDrawing(strokes: initial.strokes + [crossingUp]), loadedPages: [p1: PKDrawing(), p2: PKDrawing()])

        XCTAssertEqual(result.addedStroke?.pageID, p2)
        XCTAssertEqual(Array(result.changedPages.keys), [p2])
        let saved = try! XCTUnwrap(result.changedPages[p2]?.strokes.first)
        // frame2.origin = (16, 808), so y=830 -> 22 and y=770 -> -38
        XCTAssertEqual(saved.path[0].location.applying(saved.transform).y, 22, accuracy: 0.01)
        XCTAssertEqual(saved.path[1].location.applying(saved.transform).y, -38, accuracy: 0.01)
    }

    func testCrossPageEraseUpdatesBothPagesAndLeavesThirdUntouched() {
        let p1 = UUID(), p2 = UUID(), p3 = UUID()
        let frames: [UUID: CGRect] = [
            p1: CGRect(x: 16, y: 16, width: 612, height: 792),
            p2: CGRect(x: 16, y: 808, width: 612, height: 792),
            p3: CGRect(x: 16, y: 1600, width: 612, height: 792),
        ]
        let s1a = makeStroke(points: [CGPoint(x: 50, y: 100), CGPoint(x: 90, y: 100)], date: Date(timeIntervalSinceReferenceDate: 1), seed: 1)
        let s1b = makeStroke(points: [CGPoint(x: 50, y: 760), CGPoint(x: 90, y: 760)], date: Date(timeIntervalSinceReferenceDate: 2), seed: 2)
        let s2a = makeStroke(points: [CGPoint(x: 50, y: 20), CGPoint(x: 90, y: 20)], date: Date(timeIntervalSinceReferenceDate: 3), seed: 3)
        let s3a = makeStroke(points: [CGPoint(x: 50, y: 50), CGPoint(x: 90, y: 50)], date: Date(timeIntervalSinceReferenceDate: 4), seed: 4)
        let loaded = [p1: PKDrawing(strokes: [s1a, s1b]), p2: PKDrawing(strokes: [s2a]), p3: PKDrawing(strokes: [s3a])]

        var projection = StackInkProjection()
        let combined = projection.project(loaded, order: [p1, p2, p3], frames: frames, originY: 0)
        // Erase s1b (index 1) and s2a (index 2), leaving s1a (index 0) and s3a (index 3)
        let afterErase = PKDrawing(strokes: [combined.strokes[0], combined.strokes[3]])
        let result = projection.commit(afterErase, loadedPages: loaded)

        XCTAssertNil(result.addedStroke)
        XCTAssertEqual(Set(result.changedPages.keys), Set([p1, p2]))
        XCTAssertNil(result.changedPages[p3], "untouched page 3 is not dirtied")
        XCTAssertEqual(result.changedPages[p1]?.strokes.count, 1)
        XCTAssertEqual(result.changedPages[p2]?.strokes.count, 0)
    }

    func testPixelEraserSplitAssignsBottomFragmentToPage2() {
        let (p1, p2, frames) = twoPageFrames()
        let crossing = makeStroke(points: [CGPoint(x: 100, y: 740), CGPoint(x: 100, y: 840)],
                                  date: Date(timeIntervalSinceReferenceDate: 50), seed: 77)
        let loaded = [p1: PKDrawing(strokes: [crossing]), p2: PKDrawing()]
        var projection = StackInkProjection()
        let combined = projection.project(loaded, order: [p1, p2], frames: frames, originY: 0)
        let projectedCrossing = combined.strokes[0]

        // Simulate PencilKit pixel-erasing across the seam (stack y = 808):
        // Both fragments keep the original path + creationDate + randomSeed, differing only in mask.
        let topMask = UIBezierPath(rect: CGRect(x: 80, y: 720, width: 40, height: 60))     // local y 720..780 -> stack y 736..796 (page 1)
        let bottomMask = UIBezierPath(rect: CGRect(x: 80, y: 800, width: 40, height: 60))  // local y 800..860 -> stack y 816..876 (page 2)
        let topPiece = PKStroke(ink: projectedCrossing.ink, path: projectedCrossing.path,
                                transform: projectedCrossing.transform, mask: topMask, randomSeed: projectedCrossing.randomSeed)
        let bottomPiece = PKStroke(ink: projectedCrossing.ink, path: projectedCrossing.path,
                                   transform: projectedCrossing.transform, mask: bottomMask, randomSeed: projectedCrossing.randomSeed)

        let result = projection.commit(PKDrawing(strokes: [topPiece, bottomPiece]), loadedPages: loaded)

        XCTAssertEqual(Set(result.changedPages.keys), Set([p1, p2]))
        XCTAssertEqual(result.changedPages[p1]?.strokes.count, 1)
        XCTAssertEqual(result.changedPages[p2]?.strokes.count, 1)
    }

    func testExistingOverhangingStrokeDoesNotMigrateOnUnrelatedEdit() {
        let (p1, p2, frames) = twoPageFrames()
        // A stroke stored on page 2 whose start point overhangs slightly onto page 1 (e.g. moved by InkLasso by midpoint)
        let lassoPlaced = makeStroke(points: [CGPoint(x: 100, y: -10), CGPoint(x: 100, y: 60)],
                                     date: Date(timeIntervalSinceReferenceDate: 20), seed: 20)
        let onPage1 = makeStroke(points: [CGPoint(x: 50, y: 50), CGPoint(x: 80, y: 50)],
                                 date: Date(timeIntervalSinceReferenceDate: 21), seed: 21)
        let loaded = [p1: PKDrawing(strokes: [onPage1]), p2: PKDrawing(strokes: [lassoPlaced])]
        var projection = StackInkProjection()
        let combined = projection.project(loaded, order: [p1, p2], frames: frames, originY: 0)

        // Erase only the stroke on page 1; lassoPlaced must remain on page 2
        let result = projection.commit(PKDrawing(strokes: [combined.strokes[1]]), loadedPages: loaded)
        XCTAssertEqual(Array(result.changedPages.keys), [p1])
        XCTAssertEqual(result.changedPages[p1]?.strokes.count, 0)
        XCTAssertNil(result.changedPages[p2])
    }

    func testIdenticalSyntheticDateAndSeedAcrossPagesStaySeparated() {
        let (p1, p2, frames) = twoPageFrames()
        let sameDate = Date(timeIntervalSinceReferenceDate: 0)
        let s1 = makeStroke(points: [CGPoint(x: 40, y: 40), CGPoint(x: 80, y: 40)], date: sameDate, seed: 0)
        let s2 = makeStroke(points: [CGPoint(x: 40, y: 40), CGPoint(x: 80, y: 40)], date: sameDate, seed: 0)
        let loaded = [p1: PKDrawing(strokes: [s1]), p2: PKDrawing(strokes: [s2])]
        var projection = StackInkProjection()
        let combined = projection.project(loaded, order: [p1, p2], frames: frames, originY: 0)

        // Remove only page 1's stroke (index 0)
        let result = projection.commit(PKDrawing(strokes: [combined.strokes[1]]), loadedPages: loaded)
        XCTAssertEqual(Array(result.changedPages.keys), [p1])
        XCTAssertEqual(result.changedPages[p1]?.strokes.count, 0)
        XCTAssertNil(result.changedPages[p2])
    }

    func testChunkRebasingTranslatesStrokesAccurately() {
        let p50 = UUID()
        let frame50 = CGRect(x: 16, y: 40_000, width: 612, height: 792)
        let originY = StackInk.chunkOrigin(current: 0, windowTop: frame50.minY, windowBottom: frame50.maxY)
        XCTAssertEqual(originY, 32_000)

        var projection = StackInkProjection()
        _ = projection.project([p50: PKDrawing()], order: [p50], frames: [p50: frame50], originY: originY)

        // Draw at canvas point (116, 8100), which is stack point (116, 40_100) -> page50 local (100, 100)
        let drawn = makeStroke(points: [CGPoint(x: 116, y: 8100), CGPoint(x: 216, y: 8150)],
                               date: Date(timeIntervalSinceReferenceDate: 99), seed: 9)
        let result = projection.commit(PKDrawing(strokes: [drawn]), loadedPages: [p50: PKDrawing()])
        let saved = try! XCTUnwrap(result.changedPages[p50]?.strokes.first)
        XCTAssertEqual(saved.path[0].location.applying(saved.transform).x, 100, accuracy: 0.01)
        XCTAssertEqual(saved.path[0].location.applying(saved.transform).y, 100, accuracy: 0.01)
    }

    func testAutoAppendTrigger() {
        let lastFrame = CGRect(x: 16, y: 808, width: 612, height: 792) // maxY = 1600, threshold = 180 -> triggers >= 1420
        XCTAssertFalse(StackInk.shouldAutoAppend(strokeStackBounds: CGRect(x: 100, y: 1200, width: 50, height: 20),
                                                 lastPageFrame: lastFrame, lastPageIsBoard: false))
        XCTAssertTrue(StackInk.shouldAutoAppend(strokeStackBounds: CGRect(x: 100, y: 1410, width: 50, height: 20),
                                                lastPageFrame: lastFrame, lastPageIsBoard: false))
        XCTAssertTrue(StackInk.shouldAutoAppend(strokeStackBounds: CGRect(x: 100, y: 1590, width: 50, height: 40),
                                                lastPageFrame: lastFrame, lastPageIsBoard: false))
        XCTAssertFalse(StackInk.shouldAutoAppend(strokeStackBounds: CGRect(x: 100, y: 1590, width: 50, height: 40),
                                                 lastPageFrame: lastFrame, lastPageIsBoard: true))
        // Short page uses 25% of height instead of 180 pt
        let shortFrame = CGRect(x: 16, y: 16, width: 400, height: 400) // threshold = 100 -> triggers >= 316
        XCTAssertFalse(StackInk.shouldAutoAppend(strokeStackBounds: CGRect(x: 50, y: 250, width: 50, height: 20),
                                                 lastPageFrame: shortFrame, lastPageIsBoard: false))
        XCTAssertTrue(StackInk.shouldAutoAppend(strokeStackBounds: CGRect(x: 50, y: 310, width: 50, height: 20),
                                                lastPageFrame: shortFrame, lastPageIsBoard: false))
    }

    // MARK: End-to-end PageStackController integration tests

    @MainActor
    private func openStack(_ pages: [NotebookPage], ink: [Int: PKDrawing] = [:], flow: PageFlow = .continuous) async throws -> (document: NotebookDocument, session: EditorSession, controller: PageStackController, window: UIWindow) {
        let savedFlow = UserDefaults.standard.object(forKey: SettingsKey.pageFlow)
        let savedSmooth = UserDefaults.standard.object(forKey: SettingsKey.lineSmoothness)
        UserDefaults.standard.set(flow.rawValue, forKey: SettingsKey.pageFlow)
        UserDefaults.standard.set(LineSmoothness.standard.rawValue, forKey: SettingsKey.lineSmoothness)
        addTeardownBlock {
            UserDefaults.standard.set(savedFlow, forKey: SettingsKey.pageFlow)
            UserDefaults.standard.set(savedSmooth, forKey: SettingsKey.lineSmoothness)
        }
        let root = temporaryRoot(self)
        let defaults = PageDefaults(template: .blank, paperColor: .white, pageSize: .letter)
        let manifest = NotebookManifest(title: "Stack", defaults: defaults, pages: pages)
        let package = NotebookPackage(root: root, id: manifest.id)
        try await package.create(manifest)
        if !ink.isEmpty {
            let keyed = Dictionary(uniqueKeysWithValues: ink.map { (manifest.pages[$0.key].id, $0.value) })
            _ = try await package.write(SaveSnapshot(manifest: manifest, ink: keyed))
        }
        let document = try await NotebookDocument.open(manifest.id, root: root)
        let session = EditorSession(document: document)
        let controller = PageStackController(session: session, toolbox: Toolbox(defaults: nil))
        session.canvas = controller
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 834, height: 1194)
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = controller
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in window.isHidden = true }
        controller.view.layoutIfNeeded()
        for _ in 0..<100 where controller.canvas(forPage: 0)?.isLoaded != true {
            try? await Task.sleep(for: .seconds(0.05))
        }
        return (document, session, controller, window)
    }

    @MainActor
    func testCrossPageStrokeDrawsOnSharedCanvasAndSavesToStartingPage() async throws {
        let pages = [NotebookPage.template(.blank, color: .white, size: .letter),
                     NotebookPage.template(.blank, color: .white, size: .letter)]
        let (document, _, controller, _) = try await openStack(pages)
        document.undoManager.groupsByEvent = false
        let p0 = document.pages[0].id, p1 = document.pages[1].id
        let canvas0 = try XCTUnwrap(controller.canvas(forPage: 0))
        let canvas1 = try XCTUnwrap(controller.canvas(forPage: 1))
        XCTAssertEqual(controller.liveCanvasCount, 1)
        XCTAssertTrue(canvas0 === canvas1, "adjacent same-appearance pages share one stack canvas")
        XCTAssertTrue(canvas0.isStackCanvas)

        canvas0.take(PKInkingTool(.pen, color: .black, width: 3), ruler: false, highlighterOnly: false)
        let localCrossing = makeStroke(points: [CGPoint(x: 100, y: 760), CGPoint(x: 100, y: 840)],
                                       date: Date(timeIntervalSinceReferenceDate: 200), seed: 11)
        let canvasCrossing = StackInk.translated(localCrossing, by: controller.canvasOffset(forPage: 0))

        document.undoManager.beginUndoGrouping()
        canvas0.drawing = PKDrawing(strokes: canvas0.drawing.strokes + [canvasCrossing])
        document.undoManager.endUndoGrouping()

        let saved0 = try XCTUnwrap(document.loadedInk(p0))
        XCTAssertEqual(saved0.strokes.count, 1)
        XCTAssertGreaterThan(saved0.strokes[0].renderBounds.maxY, 792, "crossing part past the edge is kept on starting page")
        XCTAssertEqual(document.loadedInk(p1)?.strokes.count, 0, "second page is untouched")

        document.undoManager.undo()
        XCTAssertEqual(document.loadedInk(p0)?.strokes.count, 0)
        XCTAssertEqual(canvas0.drawing.strokes.count, 0)
    }

    @MainActor
    func testCrossPageEraseUpdatesBothPagesInOneUndoStep() async throws {
        let s0 = makeStroke(points: [CGPoint(x: 100, y: 750), CGPoint(x: 160, y: 750)],
                            date: Date(timeIntervalSinceReferenceDate: 300), seed: 1)
        let s1 = makeStroke(points: [CGPoint(x: 100, y: 30), CGPoint(x: 160, y: 30)],
                            date: Date(timeIntervalSinceReferenceDate: 301), seed: 2)
        let pages = [NotebookPage.template(.blank, color: .white, size: .letter),
                     NotebookPage.template(.blank, color: .white, size: .letter)]
        let (document, _, controller, _) = try await openStack(pages, ink: [0: PKDrawing(strokes: [s0]), 1: PKDrawing(strokes: [s1])])
        document.undoManager.groupsByEvent = false
        let p0 = document.pages[0].id, p1 = document.pages[1].id
        let canvas = try XCTUnwrap(controller.canvas(forPage: 0))
        let ground = try XCTUnwrap(canvas.ground)

        canvas.take(PKEraserTool(.vector), ruler: false, highlighterOnly: false)
        XCTAssertEqual(ground.drawing.strokes.count, 2)

        document.undoManager.beginUndoGrouping()
        ground.drawing = PKDrawing()
        document.undoManager.endUndoGrouping()

        XCTAssertEqual(document.loadedInk(p0)?.strokes.count, 0)
        XCTAssertEqual(document.loadedInk(p1)?.strokes.count, 0)

        document.undoManager.undo()
        XCTAssertEqual(document.loadedInk(p0)?.strokes.count, 1)
        XCTAssertEqual(document.loadedInk(p1)?.strokes.count, 1)
        XCTAssertEqual(ground.drawing.strokes.count, 2)
    }

    @MainActor
    func testMixedLightAndDarkPagesUseTwoAppearanceCanvases() async throws {
        let pages = [NotebookPage.template(.blank, color: .white, size: .letter),
                     NotebookPage.template(.blank, color: .chalkboard, size: .letter)]
        let (document, _, controller, _) = try await openStack(pages)
        document.undoManager.groupsByEvent = false
        let p0 = document.pages[0].id, p1 = document.pages[1].id
        let light = try XCTUnwrap(controller.canvas(forPage: 0))
        let dark = try XCTUnwrap(controller.canvas(forPage: 1))
        XCTAssertEqual(controller.liveCanvasCount, 2)
        XCTAssertFalse(light === dark)
        XCTAssertEqual(light.overrideUserInterfaceStyle, .light)
        XCTAssertEqual(dark.overrideUserInterfaceStyle, .dark)
        XCTAssertEqual(light.ground?.layer.compositingFilter as? String, "multiplyBlendMode")
        XCTAssertNil(dark.ground?.layer.compositingFilter)

        let s0 = StackInk.translated(makeStroke(points: [CGPoint(x: 80, y: 120), CGPoint(x: 140, y: 120)],
                                                date: Date(timeIntervalSinceReferenceDate: 400), seed: 1),
                                     by: controller.canvasOffset(forPage: 0))
        let s1 = StackInk.translated(makeStroke(points: [CGPoint(x: 90, y: 150), CGPoint(x: 150, y: 150)],
                                                date: Date(timeIntervalSinceReferenceDate: 401), seed: 2),
                                     by: controller.canvasOffset(forPage: 1))
        document.undoManager.beginUndoGrouping()
        light.drawing = PKDrawing(strokes: [s0])
        document.undoManager.endUndoGrouping()
        document.undoManager.beginUndoGrouping()
        dark.drawing = PKDrawing(strokes: [s1])
        document.undoManager.endUndoGrouping()

        XCTAssertEqual(document.loadedInk(p0)?.strokes.count, 1)
        XCTAssertEqual(document.loadedInk(p1)?.strokes.count, 1)
        let saved1 = try XCTUnwrap(document.loadedInk(p1)?.strokes.first)
        XCTAssertEqual(saved1.path[0].location.applying(saved1.transform).y, 150, accuracy: 0.01)
    }

    @MainActor
    func testWritingNearBottomOfLastPageAutoAppendsSilentlyWithoutScrolling() async throws {
        let pages = [NotebookPage.template(.blank, color: .white, size: .letter),
                     NotebookPage.template(.blank, color: .white, size: .letter)]
        let (document, session, controller, _) = try await openStack(pages)
        document.undoManager.groupsByEvent = false
        session.go(to: 1, animated: false)
        for _ in 0..<40 where controller.canvas(forPage: 1)?.isLoaded != true {
            try? await Task.sleep(for: .seconds(0.05))
        }
        let scroll = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UIScrollView }.first)
        let offsetBefore = scroll.contentOffset
        let canvas = try XCTUnwrap(controller.canvas(forPage: 1))
        canvas.take(PKInkingTool(.pen, color: .black, width: 3), ruler: false, highlighterOnly: false)

        let nearBottom = StackInk.translated(makeStroke(points: [CGPoint(x: 100, y: 700), CGPoint(x: 140, y: 740)],
                                                        date: Date(timeIntervalSinceReferenceDate: 500), seed: 3),
                                             by: controller.canvasOffset(forPage: 1))
        document.undoManager.beginUndoGrouping()
        canvas.drawing = PKDrawing(strokes: canvas.drawing.strokes + [nearBottom])
        document.undoManager.endUndoGrouping()

        XCTAssertEqual(document.pages.count, 3, "writing near the foot of the last page appends a new page")
        XCTAssertEqual(scroll.contentOffset.y, offsetBefore.y, accuracy: 1, "append is silent and does not jump the scroll")

        // Writing again near the bottom of page 1 (no longer the last page) must not append a 4th page.
        let secondStroke = StackInk.translated(makeStroke(points: [CGPoint(x: 160, y: 700), CGPoint(x: 200, y: 740)],
                                                          date: Date(timeIntervalSinceReferenceDate: 501), seed: 4),
                                               by: controller.canvasOffset(forPage: 1))
        document.undoManager.beginUndoGrouping()
        canvas.drawing = PKDrawing(strokes: canvas.drawing.strokes + [secondStroke])
        document.undoManager.endUndoGrouping()
        XCTAssertEqual(document.pages.count, 3)

        // Undo second stroke, then undo first stroke (which removes both the stroke and the auto-appended page).
        document.undoManager.undo()
        XCTAssertEqual(document.pages.count, 3)
        document.undoManager.undo()
        XCTAssertEqual(document.pages.count, 2, "undoing the triggering stroke also removes the auto-appended page")
        XCTAssertEqual(document.loadedInk(document.pages[1].id)?.strokes.count, 0)
    }

    @MainActor
    func testWhiteboardAndSingleFlowKeepPerPageCanvas() async throws {
        let singlePages = [NotebookPage.template(.blank, color: .white, size: .letter),
                           NotebookPage.template(.blank, color: .white, size: .letter)]
        let (_, _, singleController, singleWindow) = try await openStack(singlePages, flow: .single)
        let singleCanvas = try XCTUnwrap(singleController.canvas(forPage: 0))
        XCTAssertFalse(singleCanvas.isStackCanvas)
        singleWindow.isHidden = true

        let boardPages = [NotebookPage.board(template: .dotted, color: .white)]
        let (_, _, boardController, boardWindow) = try await openStack(boardPages)
        let boardCanvas = try XCTUnwrap(boardController.canvas(forPage: 0))
        XCTAssertFalse(boardCanvas.isStackCanvas)
        boardWindow.isHidden = true
    }
}
