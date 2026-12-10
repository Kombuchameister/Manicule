import XCTest
import PencilKit
@testable import Manicule

final class TutorViewportTests: XCTestCase {
    private func makeStroke(points: [CGPoint], date: Date = Date(timeIntervalSinceReferenceDate: 100), seed: UInt32 = 1,
                            color: UIColor = .black, width: CGFloat = 10) -> PKStroke {
        let ink = PKInk(.pen, color: color)
        let controlPoints = points.enumerated().map { index, point in
            PKStrokePoint(location: point, timeOffset: TimeInterval(index) * 0.01, size: CGSize(width: width, height: width),
                          opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }
        let path = PKStrokePath(controlPoints: controlPoints, creationDate: date)
        return PKStroke(ink: ink, path: path, transform: .identity, mask: nil, randomSeed: seed)
    }

    @MainActor
    private func openStack(_ pages: [NotebookPage]) async throws -> (document: NotebookDocument, session: EditorSession, controller: PageStackController, window: UIWindow) {
        let savedFlow = UserDefaults.standard.object(forKey: SettingsKey.pageFlow)
        UserDefaults.standard.set(PageFlow.continuous.rawValue, forKey: SettingsKey.pageFlow)
        addTeardownBlock {
            UserDefaults.standard.set(savedFlow, forKey: SettingsKey.pageFlow)
        }
        let root = temporaryRoot(self)
        let defaults = PageDefaults(template: .blank, paperColor: .white, pageSize: .letter)
        let manifest = NotebookManifest(title: "TutorViewport", defaults: defaults, pages: pages)
        let package = NotebookPackage(root: root, id: manifest.id)
        try await package.create(manifest)
        let document = try await NotebookDocument.open(manifest.id, root: root)
        let session = EditorSession(document: document)
        let controller = PageStackController(session: session, toolbox: Toolbox(defaults: nil))
        session.canvas = controller
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 834, height: 1000)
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
    func testVisibleViewportSpansSeamAndPicksDominantPage() async throws {
        let pages = [NotebookPage.template(.blank, color: .white, size: .letter),
                     NotebookPage.template(.blank, color: .white, size: .letter),
                     NotebookPage.template(.blank, color: .white, size: .letter)]
        let (_, _, controller, _) = try await openStack(pages)
        let scrollView = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UIScrollView }.first)
        controller.setZoom(1)
        controller.view.layoutIfNeeded()

        // Probe exact screen-points per stack-point by scrolling 100 screen points and measuring the change in stack minY.
        let initial = try XCTUnwrap(controller.visibleViewport())
        XCTAssertEqual(initial.slices.first?.index, 0)
        scrollView.contentOffset.y += 100
        controller.view.layoutIfNeeded()
        let probe = try XCTUnwrap(controller.visibleViewport())
        let scale = 100 / (probe.rect.minY - initial.rect.minY)
        let visibleHeightPts = probe.rect.height

        // Put ~35% of the visible height on Page 0 above the seam (y = 808) and ~65% on Page 1 below it.
        let targetTopStackY = 808 - visibleHeightPts * 0.35
        scrollView.contentOffset.y += (targetTopStackY - probe.rect.minY) * scale
        controller.view.layoutIfNeeded()

        let across = try XCTUnwrap(controller.visibleViewport())
        XCTAssertEqual(across.slices.map(\.index), [0, 1], "both pages around the seam should be captured")
        XCTAssertEqual(across.dominant.index, 1, "page 1 has ~65% of the visible area so it must dominate even if 30%-from-top was page 0")
        XCTAssertEqual(across.rect.minY, across.slices[0].frame.minY + across.slices[0].rect.minY, accuracy: 0.5)
        XCTAssertEqual(across.rect.maxY, across.slices[1].frame.minY + across.slices[1].rect.maxY, accuracy: 0.5)

        // When only a tiny <= 2pt sliver of page 1 peeks at the bottom edge, single-page viewport should stay Page 0.
        let sliverTopStackY = 808 - visibleHeightPts + 2
        scrollView.contentOffset.y += (sliverTopStackY - across.rect.minY) * scale
        controller.view.layoutIfNeeded()
        let single = try XCTUnwrap(controller.visibleViewport())
        XCTAssertEqual(single.slices.map(\.index), [0], "a <=2pt edge sliver should not expand the label across two pages")
    }

    func testFrameTargetsEachPageAcrossSeam() {
        let p1 = UUID(), p2 = UUID()
        let frame1 = CGRect(x: 16, y: 16, width: 612, height: 792)
        let frame2 = CGRect(x: 16, y: 808, width: 612, height: 792)
        // Viewport shows y = 608...1008 across the seam (200 pt of p1 at bottom, 200 pt of p2 at top)
        let stackRect = CGRect(x: 16, y: 608, width: 612, height: 400)
        let strip: CGFloat = 30.0 / 1030.0
        let frame = TutorSession.Frame(
            pageID: p2,
            rect: CGRect(x: 0, y: 0, width: 612, height: 200),
            stackRect: stackRect,
            slices: [
                .init(pageID: p1, frame: frame1, visibleRect: CGRect(x: 0, y: 592, width: 612, height: 200)),
                .init(pageID: p2, frame: frame2, visibleRect: CGRect(x: 0, y: 0, width: 612, height: 200)),
            ],
            strip: strip
        )

        // Middle of upper half (25% below strip -> y_content = 0.25 -> picture y = strip + 0.25 * (1 - strip))
        let upperPicY = (Double(strip) + 0.25 * Double(1 - strip)) * 1000
        let upper = frame.target(500, upperPicY)
        XCTAssertEqual(upper.pageID, p1)
        XCTAssertEqual(upper.point.x, 306, accuracy: 0.5)
        XCTAssertEqual(upper.point.y, 692, accuracy: 0.5) // 608 + 100 - 16

        // Middle of lower half (75% below strip -> stack y = 908 -> page 2 local y = 100)
        let lowerPicY = (Double(strip) + 0.75 * Double(1 - strip)) * 1000
        let lower = frame.target(250, lowerPicY)
        XCTAssertEqual(lower.pageID, p2)
        XCTAssertEqual(lower.point.x, 153, accuracy: 0.5)
        XCTAssertEqual(lower.point.y, 100, accuracy: 0.5)
    }

    func testRenderSpansSeamWithOverhangingInk() throws {
        let p1 = NotebookPage.template(.blank, color: .white, size: .letter)
        let p2 = NotebookPage.template(.blank, color: .white, size: .letter)
        let all = [p1, p2]
        let frames = PageReach.frames(all)
        let frame1 = frames[0], frame2 = frames[1]

        // Page 1 stroke near bottom overhanging past seam onto Page 2, plus a Page 2 stroke further down.
        let p1Stroke = makeStroke(points: [CGPoint(x: 100, y: 740), CGPoint(x: 500, y: 740)], seed: 1)
        let crossingStroke = makeStroke(points: [CGPoint(x: 300, y: 760), CGPoint(x: 300, y: 840)], seed: 2)
        let p2Stroke = makeStroke(points: [CGPoint(x: 100, y: 120), CGPoint(x: 500, y: 120)], seed: 3)
        let ink1 = PKDrawing(strokes: [p1Stroke, crossingStroke])
        let ink2 = PKDrawing(strokes: [p2Stroke])

        let combined1 = PageReach.ink(for: 0, in: all, frames: frames, own: ink1) { $0 == 1 ? ink2 : nil }
        let combined2 = PageReach.ink(for: 1, in: all, frames: frames, own: ink2) { $0 == 0 ? ink1 : nil }

        let vis1 = CGRect(x: 0, y: 592, width: 612, height: 200)
        let vis2 = CGRect(x: 0, y: 0, width: 612, height: 200)
        let stackRect = CGRect(x: frame1.minX, y: frame1.minY + 592, width: 612, height: 400)
        let result = try XCTUnwrap(TutorSession.render(
            slices: [
                .init(page: p1, frame: frame1, visibleRect: vis1, ink: combined1, marks: []),
                .init(page: p2, frame: frame2, visibleRect: vis2, ink: combined2, marks: []),
            ],
            stackRect: stackRect,
            assets: FileManager.default.temporaryDirectory,
            label: "Pages 1–2 of 2",
            evenHighlights: false
        ))

        let image = try XCTUnwrap(UIImage(data: result.jpeg))
        XCTAssertLessThanOrEqual(max(image.size.width, image.size.height), 1024 + 30)
        let cg = try XCTUnwrap(image.cgImage)

        func hasDarkInk(in normalizedBandY: ClosedRange<CGFloat>) -> Bool {
            let width = cg.width, height = cg.height
            guard let data = cg.dataProvider?.data, let ptr = CFDataGetBytePtr(data) else { return false }
            let bpp = cg.bitsPerPixel / 8, bpr = cg.bytesPerRow
            let y0 = max(0, min(height - 1, Int(CGFloat(height) * normalizedBandY.lowerBound)))
            let y1 = max(y0, min(height - 1, Int(CGFloat(height) * normalizedBandY.upperBound)))
            for y in y0...y1 {
                for x in (width / 8)..<(width * 7 / 8) {
                    let offset = y * bpr + x * bpp
                    if ptr[offset] < 90 && ptr[offset + 1] < 90 && ptr[offset + 2] < 90 { return true }
                }
            }
            return false
        }

        // Upper page ink band (~y 692/792 -> ~0.35 of content below strip) and lower page ink band (~y 120 -> ~0.8 of content)
        XCTAssertTrue(hasDarkInk(in: 0.20...0.45), "page 1 ink above the seam should render")
        XCTAssertTrue(hasDarkInk(in: 0.65...0.90), "page 2 ink below the seam should render")
    }

    func testSnapshotKeyIsDeterministicAndTracksChanges() {
        let id1 = UUID(), id2 = UUID()
        let r1 = CGRect(x: 0, y: 500, width: 612, height: 292)
        let r2 = CGRect(x: 0, y: 0, width: 612, height: 300)

        let keyA = TutorSession.snapshotKey(label: "Pages 1–2 of 2", slices: [
            .init(id: id1, rect: r1, appearanceKey: "app1", inkTokens: ["\(id1):r1", "\(id2):r0"], marksRevision: 0),
            .init(id: id2, rect: r2, appearanceKey: "app2", inkTokens: ["\(id2):r0", "\(id1):r1"], marksRevision: 0),
        ])
        let keyB = TutorSession.snapshotKey(label: "Pages 1–2 of 2", slices: [
            .init(id: id1, rect: r1, appearanceKey: "app1", inkTokens: ["\(id1):r1", "\(id2):r0"], marksRevision: 0),
            .init(id: id2, rect: r2, appearanceKey: "app2", inkTokens: ["\(id2):r0", "\(id1):r1"], marksRevision: 0),
        ])
        XCTAssertEqual(keyA, keyB)

        let keyChanged = TutorSession.snapshotKey(label: "Pages 1–2 of 2", slices: [
            .init(id: id1, rect: r1, appearanceKey: "app1", inkTokens: ["\(id1):r1", "\(id2):r2"], marksRevision: 0),
            .init(id: id2, rect: r2, appearanceKey: "app2", inkTokens: ["\(id2):r2", "\(id1):r1"], marksRevision: 0),
        ])
        XCTAssertNotEqual(keyA, keyChanged)
    }

    @MainActor
    func testSnapshotKeyTracksTextGeometrySameBoundsInkNeighborEditsMarksAndSurvivesAutosave() async throws {
        let root = temporaryRoot(self)
        var p0 = NotebookPage.template(.blank, color: .white, size: .letter)
        p0.items = [PageItem(content: .tape(.rose), center: CGPoint(x: 300, y: PageSize.letter.points.height - 20),
                             size: CGSize(width: 200, height: 120))]
        var p1 = NotebookPage.template(.blank, color: .white, size: .letter)
        p1.items = [PageItem(content: .text(TextBox(string: "$x + 1$")), center: CGPoint(x: 300, y: 200),
                             size: CGSize(width: 200, height: 40))]
        let manifest = NotebookManifest(title: "SnapshotKey",
                                        defaults: PageDefaults(template: .blank, paperColor: .white, pageSize: .letter),
                                        pages: [p0, p1])
        try await NotebookPackage(root: root, id: manifest.id).create(manifest)
        let document = try await NotebookDocument.open(manifest.id, root: root)

        var marksRev = 0
        let viewRect = CGRect(x: 0, y: 0, width: 612, height: 400)
        func currentKey() -> String {
            let slices = TutorSession.snapshotSlices(for: [(1, viewRect)], in: document) { _ in marksRev }
            return TutorSession.snapshotKey(label: "Page 2 of 2", slices: slices)
        }

        let initial = currentKey()
        XCTAssertEqual(initial, currentKey())

        // 1. Same item count, text content edited.
        document.updateItems(onPage: p1.id, actionName: "Edit Text") { items in
            items[0].content = .text(TextBox(string: "$x + 2$"))
        }
        let afterText = currentKey()
        XCTAssertNotEqual(afterText, initial, "same-count text edit must invalidate snapshot key")

        // 2. Same item count & text, moved position.
        document.updateItems(onPage: p1.id, actionName: "Move Item") { items in
            items[0].center = CGPoint(x: 340, y: 220)
        }
        let afterMove = currentKey()
        XCTAssertNotEqual(afterMove, afterText, "item geometry change must invalidate snapshot key")

        // 3. Ink change preserving stroke count and overall bounding box.
        let topBorder = makeStroke(points: [CGPoint(x: 100, y: 100), CGPoint(x: 400, y: 100)], seed: 10)
        let bottomBorder = makeStroke(points: [CGPoint(x: 100, y: 300), CGPoint(x: 400, y: 300)], seed: 11)
        let innerA = makeStroke(points: [CGPoint(x: 150, y: 200), CGPoint(x: 250, y: 200)], seed: 12)
        let innerB = makeStroke(points: [CGPoint(x: 200, y: 150), CGPoint(x: 200, y: 250)], seed: 13)
        let drawingA = PKDrawing(strokes: [topBorder, bottomBorder, innerA])
        let drawingB = PKDrawing(strokes: [topBorder, bottomBorder, innerB])
        XCTAssertEqual(drawingA.strokes.count, drawingB.strokes.count)
        XCTAssertEqual(drawingA.bounds.integral, drawingB.bounds.integral)

        document.canvasDidChangeInk(p1.id, to: drawingA)
        let afterInkA = currentKey()
        XCTAssertNotEqual(afterInkA, afterMove)
        document.canvasDidChangeInk(p1.id, to: drawingB)
        let afterInkB = currentKey()
        XCTAssertNotEqual(afterInkB, afterInkA, "same-count/same-bounds ink change must invalidate snapshot key")

        // 4. Autosave must NOT change the snapshot key.
        let flushed = await document.flush()
        XCTAssertTrue(flushed)
        XCTAssertEqual(currentKey(), afterInkB, "autosave must not trigger a duplicate snapshot")

        // 5. Offscreen neighbor page ink & overhanging item edits while viewing page 2.
        document.canvasDidChangeInk(p0.id, to: PKDrawing(strokes: [
            makeStroke(points: [CGPoint(x: 300, y: 760), CGPoint(x: 300, y: 840)], seed: 14),
        ]))
        let afterNeighborInk = currentKey()
        XCTAssertNotEqual(afterNeighborInk, afterInkB, "offscreen neighbor ink edit must invalidate snapshot key")

        document.updateItems(onPage: p0.id, actionName: "Move Neighbor Tape") { items in
            items[0].center = CGPoint(x: 250, y: PageSize.letter.points.height - 10)
        }
        let afterNeighborItem = currentKey()
        XCTAssertNotEqual(afterNeighborItem, afterNeighborInk, "offscreen neighbor overhanging item edit must invalidate snapshot key")

        // 6. Tutor marks revision change.
        marksRev = 1
        XCTAssertNotEqual(currentKey(), afterNeighborItem, "tutor mark change must invalidate snapshot key")
    }
}
