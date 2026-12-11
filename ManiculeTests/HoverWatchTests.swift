import XCTest
import SwiftUI
import UIKit
@testable import Manicule

/// A control's hover highlight is lit only while the pointer is over it and nothing covers it, and goes when the pointer does.
@MainActor
final class HoverWatchTests: XCTestCase {
    private var window: UIWindow!
    private var savedTipDelay: TimeInterval = 1.2
    private var savedSwitchDelay: TimeInterval = 0.25
    private var savedChainWindow: TimeInterval = 0.45

    override func setUp() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        window.isHidden = false
        savedTipDelay = HoverWatch.shared.tipDelay
        savedSwitchDelay = HoverWatch.shared.switchTipDelay
        savedChainWindow = HoverWatch.shared.tipChainWindow
    }

    override func tearDown() async throws {
        HoverWatch.shared.pointer(at: nil, in: window)
        HoverWatch.shared.tipDelay = savedTipDelay
        HoverWatch.shared.switchTipDelay = savedSwitchDelay
        HoverWatch.shared.tipChainWindow = savedChainWindow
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

    private func pumpMainRunLoop(for duration: TimeInterval) {
        RunLoop.main.run(until: Date.now.addingTimeInterval(duration))
    }

    func testHoverFlagAppearsAfterDwellDelayAndHidesWhenPencilLifts() {
        HoverWatch.shared.tipDelay = 0.08
        let button = spot(CGRect(x: 200, y: 120, width: 44, height: 44))
        button.tip = { AnyView(Text("Check Maths")) }

        HoverWatch.shared.pointer(at: CGPoint(x: 222, y: 142), in: window)
        XCTAssertTrue(button.isLit)
        XCTAssertNil(HoverWatch.shared.shownTipSpot, "flag should wait for the dwell delay")

        pumpMainRunLoop(for: 0.14)
        XCTAssertTrue(HoverWatch.shared.shownTipSpot === button)
        XCTAssertNotNil(HoverWatch.shared.shownTipFrame)

        HoverWatch.shared.pointer(at: nil, in: window)
        XCTAssertNil(HoverWatch.shared.shownTipSpot, "lifting the Pencil away dismisses the flag immediately")
        XCTAssertNil(HoverWatch.shared.shownTipFrame)
    }

    func testHoverFlagChainsQuicklyAcrossAdjacentButtonsAndResetsAfterLift() {
        HoverWatch.shared.tipDelay = 0.22
        HoverWatch.shared.switchTipDelay = 0.04
        HoverWatch.shared.tipChainWindow = 0.50

        let first = spot(CGRect(x: 200, y: 120, width: 44, height: 44))
        first.tip = { AnyView(Text("Compute Maths")) }
        let second = spot(CGRect(x: 244, y: 120, width: 44, height: 44), in: first.superview)
        second.tip = { AnyView(Text("Check Maths")) }

        // Dwell on first button until flagged.
        HoverWatch.shared.pointer(at: CGPoint(x: 222, y: 142), in: window)
        pumpMainRunLoop(for: 0.28)
        XCTAssertTrue(HoverWatch.shared.shownTipSpot === first)

        // Glide directly to adjacent button: uses shorter switchTipDelay.
        HoverWatch.shared.pointer(at: CGPoint(x: 266, y: 142), in: window)
        XCTAssertNil(HoverWatch.shared.shownTipSpot)
        pumpMainRunLoop(for: 0.08)
        XCTAssertTrue(HoverWatch.shared.shownTipSpot === second, "gliding from a flagged button shows the next flag quickly")

        // Lifting the Pencil resets the chain back to full tipDelay.
        HoverWatch.shared.pointer(at: nil, in: window)
        HoverWatch.shared.pointer(at: CGPoint(x: 222, y: 142), in: window)
        pumpMainRunLoop(for: 0.08)
        XCTAssertNil(HoverWatch.shared.shownTipSpot, "after lifting the Pencil, full dwell delay is required again")

        pumpMainRunLoop(for: 0.20)
        XCTAssertTrue(HoverWatch.shared.shownTipSpot === first)
    }

    func testCoveringOrDisablingButtonHidesItsHoverFlag() {
        HoverWatch.shared.tipDelay = 0.05
        HoverWatch.shared.switchTipDelay = 0.03
        let button = spot(CGRect(x: 300, y: 120, width: 44, height: 44))
        button.tip = { AnyView(Text("Eraser")) }

        HoverWatch.shared.pointer(at: CGPoint(x: 322, y: 142), in: window)
        pumpMainRunLoop(for: 0.10)
        XCTAssertTrue(HoverWatch.shared.shownTipSpot === button)

        // Covering view hides the flag.
        let cover = UIView(frame: window.bounds)
        window.addSubview(cover)
        HoverWatch.shared.look()
        XCTAssertNil(HoverWatch.shared.shownTipSpot)

        // Uncovering and re-dwelling restores it, then disabling hides it.
        cover.removeFromSuperview()
        HoverWatch.shared.look()
        pumpMainRunLoop(for: 0.10)
        XCTAssertTrue(HoverWatch.shared.shownTipSpot === button)

        button.isEnabled = false
        HoverWatch.shared.spotUpdated(button)
        XCTAssertNil(HoverWatch.shared.shownTipSpot, "disabled controls dismiss any shown flag")
    }

    func testTooltipFramePositionsCleanlyAroundBarsAndEdges() {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let safeArea = UIEdgeInsets(top: 24, left: 0, bottom: 20, right: 0)
        let tipSize = CGSize(width: 96, height: 28)

        // Top bar button flips below when there isn't room above.
        let topBarAnchor = CGRect(x: 700, y: 28, width: 44, height: 44)
        let topFrame = HoverWatch.tooltipFrame(anchor: topBarAnchor, tipSize: tipSize, in: bounds, safeArea: safeArea)
        XCTAssertGreaterThanOrEqual(topFrame.minY, topBarAnchor.maxY)
        XCTAssertLessThanOrEqual(topFrame.maxX, bounds.maxX - 8)

        // Lower toolbar button places above.
        let lowAnchor = CGRect(x: 380, y: 200, width: 44, height: 44)
        let lowFrame = HoverWatch.tooltipFrame(anchor: lowAnchor, tipSize: tipSize, in: bounds, safeArea: safeArea)
        XCTAssertLessThanOrEqual(lowFrame.maxY, lowAnchor.minY)
        XCTAssertEqual(lowFrame.midX, lowAnchor.midX, accuracy: 0.5)

        // Left-edge clamping.
        let leftEdgeAnchor = CGRect(x: 4, y: 200, width: 44, height: 44)
        let leftEdgeFrame = HoverWatch.tooltipFrame(anchor: leftEdgeAnchor, tipSize: tipSize, in: bounds, safeArea: safeArea)
        XCTAssertGreaterThanOrEqual(leftEdgeFrame.minX, 8)

        // Leading vertical rail places to the right.
        let leadingRailAnchor = CGRect(x: 8, y: 300, width: 44, height: 44)
        let leadingFrame = HoverWatch.tooltipFrame(anchor: leadingRailAnchor, tipSize: tipSize, in: bounds, safeArea: safeArea)
        XCTAssertGreaterThanOrEqual(leadingFrame.minX, leadingRailAnchor.maxX)

        // Trailing vertical rail places to the left.
        let trailingRailAnchor = CGRect(x: 748, y: 300, width: 44, height: 44)
        let trailingFrame = HoverWatch.tooltipFrame(anchor: trailingRailAnchor, tipSize: tipSize, in: bounds, safeArea: safeArea)
        XCTAssertLessThanOrEqual(trailingFrame.maxX, trailingRailAnchor.minX)
    }
}
