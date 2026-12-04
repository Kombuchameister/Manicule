import XCTest
import PencilKit
@testable import Manicule

/// Shapes a tap picks up whole: their records, their geometry read back from their strokes, and reshaping them.
@MainActor
final class ShapeObjectTests: XCTestCase {
    private let pen = PKInkingTool(.pen, color: .black, width: 3)
    private let paper = PageDefaults(template: .blank, paperColor: .white, pageSize: .letter)

    private func assertClose(_ a: CGPoint, _ b: CGPoint, _ accuracy: CGFloat = 0.01, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThanOrEqual(hypot(a.x - b.x, a.y - b.y), accuracy, "\(a) is not \(b). \(message)", file: file, line: line)
    }

    private func writing(at origin: CGPoint) -> PKStroke {
        let points = (0..<30).map { CGPoint(x: origin.x + CGFloat($0) * 2, y: origin.y + 6 * sin(CGFloat($0) / 2)) }
        return ShapeSnap.stroke(through: points, tool: pen)
    }

    private let rectangle = SnappedShape.polygon([CGPoint(x: 100, y: 100), CGPoint(x: 300, y: 100), CGPoint(x: 300, y: 220), CGPoint(x: 100, y: 220)])

    func testEveryShapeIsReadBackFromItsStrokeAsItWasDrawn() throws {
        let shapes: [SnappedShape] = [
            .line(CGPoint(x: 10, y: 20), CGPoint(x: 200, y: 80)),
            .arrow(CGPoint(x: 10, y: 20), CGPoint(x: 200, y: 80), head: 16),
            .polyline([CGPoint(x: 10, y: 10), CGPoint(x: 100, y: 10), CGPoint(x: 100, y: 90)]),
            rectangle,
            .polygon([CGPoint(x: 150, y: 50), CGPoint(x: 250, y: 200), CGPoint(x: 50, y: 200)]),
            .ellipse(center: CGPoint(x: 200, y: 300), radii: CGSize(width: 90, height: 40), rotation: 0.4),
        ]
        for shape in shapes {
            let stroke = ShapeSnap.stroke(shape, tool: pen, startingNear: CGPoint(x: 120, y: 90))
            XCTAssertEqual(ShapeObjects.kind(of: stroke), shape.recordKind, "\(shape)")
            let read = try XCTUnwrap(ShapeObjects.shape(of: stroke, kind: shape.recordKind), "\(shape)")
            XCTAssertEqual(read.recordKind, shape.recordKind)
            switch (shape, read) {
            case (.ellipse(let c1, let r1, let t1), .ellipse(let c2, let r2, let t2)):
                assertClose(c1, c2, 0.05)
                XCTAssertEqual(r1.width, r2.width, accuracy: 0.05)
                XCTAssertEqual(r1.height, r2.height, accuracy: 0.05)
                XCTAssertEqual(t1, t2, accuracy: 0.001)
            case (.arrow(let a1, let b1, let h1), .arrow(let a2, let b2, let h2)):
                assertClose(a1, a2)
                assertClose(b1, b2)
                XCTAssertEqual(h1, h2, accuracy: 0.01)
            case (.polygon(let c1), .polygon(let c2)):
                XCTAssertEqual(Set(c1.map { "\(Int($0.x.rounded())),\(Int($0.y.rounded()))" }), Set(c2.map { "\(Int($0.x.rounded())),\(Int($0.y.rounded()))" }),
                               "the same corners, from whichever the stroke began at")
            default:
                XCTAssertEqual(ShapeObjects.grips(of: shape).count, ShapeObjects.grips(of: read).count)
                for (a, b) in zip(ShapeObjects.grips(of: shape), ShapeObjects.grips(of: read)) { assertClose(a, b) }
            }
        }
        XCTAssertNil(ShapeObjects.kind(of: writing(at: CGPoint(x: 10, y: 10))), "handwriting is no shape")
    }

    func testAShapeMovedTurnedOrStretchedByTheLassoIsStillReadAsItsShape() throws {
        let page = UUID(), frames = [page: CGRect(x: 0, y: 0, width: 612, height: 792)]
        let ellipse = ShapeSnap.stroke(.ellipse(center: CGPoint(x: 200, y: 200), radii: CGSize(width: 80, height: 50), rotation: 0), tool: pen, startingNear: .zero)
        let box = ShapeSnap.stroke(rectangle, tool: pen, startingNear: .zero)
        let drawings = [page: PKDrawing(strokes: [ellipse, box])]
        let turned = InkLasso.changed([page: [0, 1]], by: InkBox.turning(by: .pi / 6, about: CGPoint(x: 200, y: 200)), drawings: drawings, frames: frames)
        let turnedInk = try XCTUnwrap(turned.drawings[page])
        guard case .ellipse(let center, let radii, let rotation) = try XCTUnwrap(ShapeObjects.shape(of: turnedInk.strokes[0], kind: .ellipse)) else { return XCTFail() }
        assertClose(center, CGPoint(x: 200, y: 200), 0.05)
        XCTAssertEqual(radii.width, 80, accuracy: 0.05)
        XCTAssertEqual(radii.height, 50, accuracy: 0.05)
        XCTAssertEqual(rotation, .pi / 6, accuracy: 0.001)
        guard case .polygon(let corners) = try XCTUnwrap(ShapeObjects.shape(of: turnedInk.strokes[1], kind: .polygon)) else { return XCTFail() }
        XCTAssertTrue(ShapeObjects.isRectangle(corners), "a rectangle turned is a rectangle")
        XCTAssertEqual(ShapeObjects.turn(of: .polygon(corners)), .pi / 6, accuracy: 0.001, "its box turns with it")

        let wide = InkBox(center: CGPoint(x: 200, y: 160), size: CGSize(width: 200, height: 120)).stretching(by: CGSize(width: 1.5, height: 1), holding: CGPoint(x: 100, y: 160))
        let stretched = InkLasso.changed([page: [0, 1]], by: wide, drawings: drawings, frames: frames)
        let stretchedInk = try XCTUnwrap(stretched.drawings[page])
        guard case .ellipse(_, let wider, _) = try XCTUnwrap(ShapeObjects.shape(of: stretchedInk.strokes[0], kind: .ellipse)) else { return XCTFail() }
        XCTAssertEqual(wider.width, 120, accuracy: 0.1, "stretched one way, an ellipse is an ellipse still")
        guard case .polygon(let longer) = try XCTUnwrap(ShapeObjects.shape(of: stretchedInk.strokes[1], kind: .polygon)) else { return XCTFail() }
        XCTAssertEqual(ShapeRecognizer.bounds(of: longer).width, 300, accuracy: 0.1)
        XCTAssertEqual(stretchedInk.strokes[1].path.creationDate, box.path.creationDate, "and still the stroke its record knows")
    }

    func testRecordsAreKeptInThePageAndReadBack() throws {
        var page = paper.newPage()
        XCTAssertTrue(page.shapes.isEmpty)
        let label = UUID(), stamp = Date(timeIntervalSinceReferenceDate: 786_543_210.123456789)
        page.shapes = [ShapeRecord(kind: .polygon, strokes: [stamp]), ShapeRecord(kind: .figure, strokes: [stamp, stamp.addingTimeInterval(0.001)], items: [label])]
        page.extra["shapes"] = .array((page.extra["shapes"]?.arrayValue ?? []) + [.object(["kind": .string("hexagram")])])
        let data = try JSONEncoder().encode(page.extra["shapes"])
        page.extra["shapes"] = try JSONDecoder().decode(JSONValue.self, from: data)
        XCTAssertEqual(page.shapes.count, 2, "a record of a kind this build doesn't know is passed over")
        XCTAssertEqual(page.shapes[0].strokes, [stamp], "stamps come back exactly")
        XCTAssertEqual(page.shapes[1].items, [label])
        page.shapes = []
        XCTAssertEqual(page.extra["shapes"]?.arrayValue?.count, 1, "and kept as it was")

        let ink = PKDrawing(strokes: [ShapeSnap.stroke(rectangle, tool: pen, startingNear: .zero)])
        let back = try PKDrawing(data: ink.dataRepresentation())
        XCTAssertEqual(back.strokes[0].path.creationDate, ink.strokes[0].path.creationDate, "PencilKit keeps a stroke's stamp exactly")
    }

    func testATapPicksTheShapeAloneAndNotTheWritingOverIt() throws {
        let box = ShapeSnap.stroke(rectangle, tool: pen, startingNear: .zero)
        let plain = ShapeSnap.stroke(.line(CGPoint(x: 100, y: 400), CGPoint(x: 300, y: 400)), tool: pen, startingNear: .zero)
        let ink = PKDrawing(strokes: [box, writing(at: CGPoint(x: 120, y: 150)), writing(at: CGPoint(x: 280, y: 100)), plain])
        let records = [ShapeRecord(rectangle, stroke: box)]
        XCTAssertEqual(ShapeObjects.hit(at: CGPoint(x: 200, y: 104), in: ink, records: records, reach: 12)?.strokes, [0], "on its side")
        XCTAssertEqual(ShapeObjects.hit(at: CGPoint(x: 302, y: 160), in: ink, records: records, reach: 12)?.strokes, [0])
        XCTAssertNil(ShapeObjects.hit(at: CGPoint(x: 200, y: 160), in: ink, records: records, reach: 12), "inside it, on nothing")
        XCTAssertNil(ShapeObjects.hit(at: CGPoint(x: 140, y: 152), in: ink, records: records, reach: 12), "on the writing inside it")
        XCTAssertNil(ShapeObjects.hit(at: CGPoint(x: 200, y: 400), in: ink, records: records, reach: 12), "a shape with no record is plain ink")

        var erased = box
        erased.mask = UIBezierPath(rect: CGRect(x: 0, y: 0, width: 200, height: 200))
        XCTAssertNil(ShapeObjects.hit(at: CGPoint(x: 200, y: 104), in: PKDrawing(strokes: [erased]), records: records, reach: 12),
                     "partly rubbed out, it is no longer the shape it was")

        let dashes = (0..<4).map { ShapeSnap.stroke(through: [CGPoint(x: 400 + CGFloat($0) * 20, y: 500), CGPoint(x: 410 + CGFloat($0) * 20, y: 500)], tool: pen) }
        let figure = PKDrawing(strokes: [writing(at: CGPoint(x: 400, y: 480))] + dashes)
        let group = ShapeRecord(kind: .figure, strokes: dashes.map(\.path.creationDate), items: [UUID()])
        XCTAssertEqual(ShapeObjects.hit(at: CGPoint(x: 445, y: 501), in: figure, records: [group], reach: 6)?.strokes, [1, 2, 3, 4], "a figure comes whole")
    }

    func testDraggingAPointReshapesTheShape() throws {
        guard case .polygon(let resized) = ShapeObjects.reshaped(rectangle, dragging: 2, to: CGPoint(x: 360, y: 300)) else { return XCTFail() }
        XCTAssertTrue(ShapeObjects.isRectangle(resized), "a rectangle's corner keeps it a rectangle")
        assertClose(resized[0], CGPoint(x: 100, y: 100), 0.01, "the opposite corner stays")
        assertClose(resized[2], CGPoint(x: 360, y: 300))
        assertClose(resized[1], CGPoint(x: 360, y: 100))
        assertClose(resized[3], CGPoint(x: 100, y: 300))
        XCTAssertEqual(ShapeObjects.handles(for: rectangle), [.top, .bottom, .left, .right, .knob])

        let triangle = SnappedShape.polygon([CGPoint(x: 150, y: 50), CGPoint(x: 250, y: 200), CGPoint(x: 50, y: 200)])
        guard case .polygon(let moved) = ShapeObjects.reshaped(triangle, dragging: 0, to: CGPoint(x: 60, y: 40)) else { return XCTFail() }
        XCTAssertEqual(moved, [CGPoint(x: 60, y: 40), CGPoint(x: 250, y: 200), CGPoint(x: 50, y: 200)], "any other corner goes where it is dragged")

        guard case .line(let a, let b) = ShapeObjects.reshaped(.line(CGPoint(x: 10, y: 10), CGPoint(x: 100, y: 50)), dragging: 1, to: CGPoint(x: 200, y: 12)) else { return XCTFail() }
        assertClose(a, CGPoint(x: 10, y: 10))
        assertClose(b, CGPoint(x: 200, y: 10), 0.01, "an end dragged nearly level is made level")
        XCTAssertEqual(ShapeObjects.handles(for: .line(a, b)), [.knob])

        let box = ShapeSnap.stroke(rectangle, tool: pen, startingNear: .zero)
        let redrawn = try XCTUnwrap(ShapeObjects.stroke(box, reshapedAs: .polygon(resized)))
        XCTAssertEqual(redrawn.path.creationDate, box.path.creationDate, "reshaped, it is the same stroke to its record")
        XCTAssertEqual(redrawn.path.first?.size, box.path.first?.size, "with the same nib")
        XCTAssertEqual(redrawn.ink.color, box.ink.color)
        guard case .polygon(let read) = try XCTUnwrap(ShapeObjects.shape(of: redrawn, kind: .polygon)) else { return XCTFail() }
        XCTAssertEqual(ShapeRecognizer.bounds(of: read).width, 260, accuracy: 0.01)
    }

    // MARK: On the pages

    private func openEditor(ink: PKDrawing, shapes: [ShapeRecord], items: [PageItem] = []) async throws -> (session: EditorSession, controller: PageStackController) {
        let flow = UserDefaults.standard.object(forKey: SettingsKey.pageFlow)
        UserDefaults.standard.set(PageFlow.continuous.rawValue, forKey: SettingsKey.pageFlow)
        addTeardownBlock { UserDefaults.standard.set(flow, forKey: SettingsKey.pageFlow) }
        let root = temporaryRoot(self)
        var first = paper.newPage()
        first.shapes = shapes
        first.items = items
        let manifest = NotebookManifest(title: "Notes", defaults: paper, pages: [first, paper.newPage()])
        let package = NotebookPackage(root: root, id: manifest.id)
        try await package.create(manifest)
        _ = try await package.write(SaveSnapshot(manifest: manifest, ink: [manifest.pages[0].id: ink]))
        let session = EditorSession(document: try await NotebookDocument.open(manifest.id, root: root))
        let controller = PageStackController(session: session, toolbox: Toolbox(defaults: nil))
        session.canvas = controller
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 834, height: 1194)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in window.isHidden = true }
        controller.view.layoutIfNeeded()
        for _ in 0..<100 where controller.canvas(forPage: 0)?.isLoaded != true { try? await Task.sleep(for: .seconds(0.05)) }
        return (session, controller)
    }

    /// Where a point of the first page lies in the stack.
    private func onFirstPage(_ controller: PageStackController, _ point: CGPoint) throws -> CGPoint {
        let canvas = try XCTUnwrap(controller.canvas(forPage: 0))
        let slot = try XCTUnwrap(canvas.superview)
        let scale = slot.bounds.width / 612
        return CGPoint(x: slot.frame.minX / scale + point.x, y: slot.frame.minY / scale + point.y)
    }

    func testATapPicksUpTheShapeAndADuplicateIsAShapeOfItsOwn() async throws {
        let box = ShapeSnap.stroke(rectangle, tool: pen, startingNear: .zero)
        let ink = PKDrawing(strokes: [box, writing(at: CGPoint(x: 120, y: 150)), writing(at: CGPoint(x: 150, y: 180))])
        let (session, controller) = try await openEditor(ink: ink, shapes: [ShapeRecord(rectangle, stroke: box)])
        let document = session.document, first = document.pages[0].id
        XCTAssertFalse(controller.pickShape(at: try onFirstPage(controller, CGPoint(x: 140, y: 152))), "writing is not a shape")
        XCTAssertTrue(controller.pickShape(at: try onFirstPage(controller, CGPoint(x: 200, y: 101))))
        XCTAssertEqual(session.inkSelectionCount, 1, "only the rectangle, and none of the writing in it")

        controller.duplicateInkSelection()
        let strokes = try XCTUnwrap(document.loadedInk(first)?.strokes)
        XCTAssertEqual(strokes.count, 4)
        XCTAssertNotEqual(strokes[3].path.creationDate, box.path.creationDate, "the copy is a stroke of its own")
        XCTAssertEqual(document.pages[0].shapes.count, 2, "with a record of its own")
        XCTAssertEqual(session.inkSelectionCount, 1, "and it is what is picked up now")
        document.undoManager.undo()
        XCTAssertEqual(document.loadedInk(first)?.strokes.count, 3)
        XCTAssertEqual(document.pages[0].shapes.count, 1, "Undo takes the copy and its record away in one step")

        controller.clearInkSelection()
        XCTAssertEqual(session.inkSelectionCount, 0)
        XCTAssertTrue(controller.pickShape(at: try onFirstPage(controller, CGPoint(x: 299, y: 160))))
        XCTAssertEqual(session.inkSelectionCount, 1, "picked up again after being put down")
    }

    func testAKeptFigureIsPickedUpWholeWithItsLabels() async throws {
        let dashes = (0..<4).map { index in
            AgentMark.stroke([CGPoint(x: 100 + CGFloat(index) * 30, y: 300), CGPoint(x: 115 + CGFloat(index) * 30, y: 300)], ink: PKInk(.pen, color: .red),
                             width: 4, date: Date().addingTimeInterval(0.001 * Double(index)))
        }
        let label = PageItem(content: .text(TextBox(string: "A")), center: CGPoint(x: 90, y: 290), size: CGSize(width: 20, height: 20))
        let ink = PKDrawing(strokes: [writing(at: CGPoint(x: 100, y: 310))] + dashes)
        let record = ShapeRecord(kind: .figure, strokes: dashes.map(\.path.creationDate), items: [label.id])
        let (session, controller) = try await openEditor(ink: ink, shapes: [record], items: [label])
        XCTAssertTrue(controller.pickShape(at: try onFirstPage(controller, CGPoint(x: 165, y: 300))))
        XCTAssertEqual(session.inkSelectionCount, 4, "every stroke of the figure, and not the writing under it")
    }

    func testAShapeTurnedIntoAnotherFillsTheSameBoxAndReadsAsItsNewStyle() throws {
        let turned = ShapeChoice.rectangle.shape(center: CGPoint(x: 200, y: 160), size: CGSize(width: 200, height: 120), turn: 0.3)
        let box = ShapeObjects.box(of: turned)
        assertClose(box.center, CGPoint(x: 200, y: 160))
        XCTAssertEqual(box.size.width, 200, accuracy: 0.01)
        XCTAssertEqual(box.size.height, 120, accuracy: 0.01)
        XCTAssertEqual(box.turn, 0.3, accuracy: 0.001)
        let original = ShapeSnap.stroke(rectangle, tool: pen, startingNear: .zero)
        for style in ShapeChoice.allCases {
            let shape = style.shape(center: CGPoint(x: 200, y: 160), size: CGSize(width: 200, height: 120), turn: 0)
            XCTAssertEqual(ShapeChoice(shape), style, "\(style) reads back as itself")
            let stroke = try XCTUnwrap(ShapeObjects.stroke(original, reshapedAs: shape))
            XCTAssertEqual(stroke.path.creationDate, original.path.creationDate, "still the same stroke to its record")
            XCTAssertEqual(ShapeObjects.kind(of: stroke), style.recordKind, "\(style)")
            let read = try XCTUnwrap(ShapeObjects.shape(of: stroke, kind: style.recordKind))
            XCTAssertEqual(ShapeChoice(read), style)
            let filled = ShapeObjects.box(of: read)
            XCTAssertEqual(filled.size.width, 200, accuracy: 0.5, "\(style) fills the box's width")
            XCTAssertEqual(filled.size.height, 120, accuracy: 0.5, "\(style) fills the box's height")
        }
    }
}
