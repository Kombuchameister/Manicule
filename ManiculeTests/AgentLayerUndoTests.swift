import XCTest
@testable import Manicule

/// The assistant's red marks before they are kept: a swipe can't carry one off the page, and moving, erasing or
/// dismissing one is undone from the notebook's Undo.
@MainActor
final class AgentLayerUndoTests: XCTestCase {
    private let page = UUID()

    /// The notebook's own undo manager, which drops steps from targets it doesn't know: the marks' once went that way.
    private func layer() -> (AgentLayer, UndoManager) {
        let layer = AgentLayer(), undo = DocumentUndoManager()
        undo.groupsByEvent = false
        layer.undoManager = undo
        return (layer, undo)
    }

    private func step(_ undo: UndoManager, _ body: () -> Void) {
        undo.beginUndoGrouping()
        body()
        undo.endUndoGrouping()
    }

    private func bounds(_ layer: AgentLayer) -> CGRect? { layer.marks(on: page).first?.bounds }

    func testASwipeKeepsTheMarkOnThePage() throws {
        let (layer, _) = layer()
        let id = layer.add(.rectangle(CGRect(x: 100, y: 100, width: 50, height: 40)), on: page)
        let size = CGSize(width: 800, height: 1000)
        layer.move(id, by: CGSize(width: 5_000, height: -5_000), on: page, within: size)
        let moved = try XCTUnwrap(bounds(layer))
        XCTAssertLessThanOrEqual(moved.maxX, size.width + 0.5)
        XCTAssertGreaterThanOrEqual(moved.minY, -0.5)
        XCTAssertTrue(CGRect(origin: .zero, size: size).insetBy(dx: -1, dy: -1).contains(moved))
    }

    func testAMoveIsUndoneAndRedone() throws {
        let (layer, undo) = layer()
        let id = layer.add(.rectangle(CGRect(x: 100, y: 100, width: 50, height: 40)), on: page)
        let start = try XCTUnwrap(bounds(layer))
        let before = layer.marks
        step(undo) {
            layer.move(id, by: CGSize(width: 30, height: 0), on: page)
            layer.move(id, by: CGSize(width: 30, height: 0), on: page)
            layer.recordUndo("Move Tutor's Mark", before: before)
        }
        let end = try XCTUnwrap(bounds(layer))
        XCTAssertEqual(end.minX, start.minX + 60, accuracy: 0.5)
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        XCTAssertEqual(try XCTUnwrap(bounds(layer)).minX, start.minX, accuracy: 0.5, "one drag is one undo")
        undo.redo()
        XCTAssertEqual(try XCTUnwrap(bounds(layer)).minX, end.minX, accuracy: 0.5)
    }

    func testDismissAndEraseAreUndone() {
        let (layer, undo) = layer()
        let id = layer.add(.rectangle(CGRect(x: 10, y: 10, width: 20, height: 20)), on: page)
        layer.add(.rectangle(CGRect(x: 50, y: 50, width: 20, height: 20)), on: page)
        step(undo) { layer.remove(id) }
        XCTAssertEqual(layer.count, 1)
        step(undo) { layer.clear(undoName: "Dismiss Tutor's Marks") }
        XCTAssertTrue(layer.isEmpty)
        undo.undo()
        XCTAssertEqual(layer.count, 1, "Dismiss is undone")
        undo.undo()
        XCTAssertEqual(layer.count, 2, "the erase is undone")
    }

    func testANoOpRecordsNothing() {
        let (layer, undo) = layer()
        layer.add(.rectangle(CGRect(x: 10, y: 10, width: 20, height: 20)), on: page)
        undo.groupsByEvent = true
        layer.recordUndo("Move Tutor's Mark", before: layer.marks)
        XCTAssertFalse(undo.canUndo, "a tap on a mark that didn't move it leaves nothing to undo")
    }
}
