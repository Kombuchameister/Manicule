import XCTest
import UIKit
@testable import Manicule

/// A control's hover highlight is lit only while the pointer is over it and nothing covers it, and goes when the pointer does.
@MainActor
final class HoverWatchTests: XCTestCase {
    private var window: UIWindow!

    override func setUp() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        window.isHidden = false
    }

    override func tearDown() async throws {
        HoverWatch.shared.pointer(at: nil, in: window)
        window.isHidden = true
        window = nil
    }

    /// A bar the size of the window that takes touches, as a hosting view does, holding a spot at `frame`.
    private func spot(_ frame: CGRect, in host: UIView? = nil) -> HoverSpotView {
        let host = host ?? {
            let view = UIView(frame: window.bounds)
            window.addSubview(view)
            return view
        }()
        let spot = HoverSpotView(frame: frame)
        spot.isUserInteractionEnabled = false
        host.addSubview(spot)
        return spot
    }

    func testTheControlUnderThePointerIsLitAndGoesOutWhenThePencilIsLiftedAway() {
        let add = spot(CGRect(x: 600, y: 30, width: 44, height: 44))
        let camera = spot(CGRect(x: 644, y: 30, width: 44, height: 44), in: add.superview)
        var lit: [Bool] = []
        add.light = { lit.append($0) }

        HoverWatch.shared.pointer(at: CGPoint(x: 620, y: 50), in: window)
        XCTAssertTrue(add.isLit)
        XCTAssertFalse(camera.isLit)

        HoverWatch.shared.pointer(at: CGPoint(x: 660, y: 50), in: window)
        XCTAssertFalse(add.isLit, "one control at a time")
        XCTAssertTrue(camera.isLit)

        HoverWatch.shared.pointer(at: nil, in: window)
        XCTAssertFalse(camera.isLit, "lifting the Pencil away puts it out, whatever the system says")
        XCTAssertEqual(lit, [true, false])
    }

    func testACoverOverTheControlPutsItOut() {
        let camera = spot(CGRect(x: 644, y: 30, width: 44, height: 44))
        HoverWatch.shared.pointer(at: CGPoint(x: 660, y: 50), in: window)
        XCTAssertTrue(camera.isLit)

        let cover = UIView(frame: window.bounds)
        window.addSubview(cover)
        HoverWatch.shared.look()
        XCTAssertFalse(camera.isLit, "under a camera or a card the control is out of reach")

        cover.removeFromSuperview()
        HoverWatch.shared.look()
        XCTAssertTrue(camera.isLit)
    }

    func testTheHighlightKeepsToItsControlWhenTheBarMovesIt() {
        let add = spot(CGRect(x: 600, y: 30, width: 44, height: 44))
        HoverWatch.shared.pointer(at: CGPoint(x: 620, y: 50), in: window)
        XCTAssertTrue(add.isLit)
        add.frame.origin.x = 520
        HoverWatch.shared.look()
        XCTAssertFalse(add.isLit, "moved out from under a still pointer, it goes out")
    }

    func testTheSmallestControlUnderThePointerIsLitAndOneLeavingTheWindowGoesOut() {
        let row = spot(CGRect(x: 0, y: 100, width: 400, height: 60))
        let chip = spot(CGRect(x: 300, y: 110, width: 60, height: 40), in: row.superview)
        HoverWatch.shared.pointer(at: CGPoint(x: 320, y: 130), in: window)
        XCTAssertTrue(chip.isLit)
        XCTAssertFalse(row.isLit)
        chip.removeFromSuperview()
        XCTAssertFalse(chip.isLit)
        HoverWatch.shared.look()
        XCTAssertTrue(row.isLit)
    }
}
