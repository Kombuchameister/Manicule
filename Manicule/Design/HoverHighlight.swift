import SwiftUI
import UIKit

extension View {
    /// The highlight a pointer or a Pencil held over the screen puts on a control, drawn in `shape` in the control's own frame.
    ///
    /// It stands in for the system's `.hoverEffect(.highlight)`, which was left up after the Pencil had gone, under a camera or a
    /// sheet that covered its control, and where its control had stood before the bar moved it. This one is drawn by the control
    /// itself, so it moves with it, and is lit only while the pointer is over the control and nothing covers it.
    ///
    /// `behind` puts it under the control, for one whose colour is what it shows, such as an ink blot.
    func hoverPlate(_ shape: some Shape = Rectangle(), behind: Bool = false) -> some View {
        modifier(HoverPlate(shape: shape, behind: behind))
    }
}

private struct HoverPlate<S: Shape>: ViewModifier {
    let shape: S
    let behind: Bool
    @State private var lit = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        // The Mac draws no highlight under its pointer.
        if Device.isMac {
            content
        } else {
            content
                .background { if behind { plate } }
                .overlay { if !behind { plate } }
                .background { HoverSpot(lit: $lit).accessibilityHidden(true) }
        }
    }

    private var plate: some View {
        shape.fill(Color.ink.opacity(scheme == .dark ? 0.14 : 0.08))
            .opacity(lit && isEnabled ? 1 : 0)
            .animation(.easeOut(duration: 0.12), value: lit && isEnabled)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct HoverSpot: UIViewRepresentable {
    @Binding var lit: Bool

    func makeUIView(context: Context) -> HoverSpotView {
        let spot = HoverSpotView()
        spot.isUserInteractionEnabled = false
        return spot
    }

    func updateUIView(_ spot: HoverSpotView, context: Context) {
        let binding = $lit
        spot.light = { on in if binding.wrappedValue != on { binding.wrappedValue = on } }
        // Lit before it was told whom to tell.
        if spot.isLit != lit { DispatchQueue.main.async { if binding.wrappedValue != spot.isLit { binding.wrappedValue = spot.isLit } } }
    }
}

/// The place a control's highlight may be lit, kept in step with the pointer by `HoverWatch`.
final class HoverSpotView: UIView {
    var light: ((Bool) -> Void)?
    fileprivate(set) var isLit = false

    fileprivate func setLit(_ on: Bool) {
        guard on != isLit else { return }
        isLit = on
        light?(on)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { setLit(false) }
        HoverWatch.shared.join(self)
    }
}

/// Follows the pointer and a hovering Pencil over each window, and lights the one control under it.
///
/// A control is lit only while it is the smallest one under the pointer and the view the window would give a touch there is the
/// control's or holds it: a card, sheet or camera over it puts it out. Whatever the system says about the pointer having left a
/// control, the highlight goes when the Pencil is lifted away, touches down, or the pointer leaves the window.
@MainActor
final class HoverWatch: NSObject, UIGestureRecognizerDelegate {
    static let shared = HoverWatch()

    private struct Kept { weak var spot: HoverSpotView? }
    private var spots: [Kept] = []
    private var points: [ObjectIdentifier: CGPoint] = [:]
    private weak var lit: HoverSpotView?
    private var observer: CFRunLoopObserver?

    func join(_ spot: HoverSpotView) {
        spots.removeAll { $0.spot == nil }
        if !spots.contains(where: { $0.spot === spot }) { spots.append(Kept(spot: spot)) }
        if let window = spot.window { watch(window) }
    }

    private func watch(_ window: UIWindow) {
        guard !(window.gestureRecognizers ?? []).contains(where: { $0 is HoverWatchRecognizer }) else { return }
        let recognizer = HoverWatchRecognizer(target: self, action: #selector(hovered(_:)))
        recognizer.cancelsTouchesInView = false
        recognizer.delegate = self
        window.addGestureRecognizer(recognizer)
    }

    @objc private func hovered(_ recognizer: UIHoverGestureRecognizer) {
        guard let window = recognizer.view as? UIWindow else { return }
        switch recognizer.state {
        case .began, .changed: pointer(at: recognizer.location(in: window), in: window)
        default: pointer(at: nil, in: window)
        }
    }

    /// Where the pointer is over `window`, nil once it has gone: lifted away, touched down, or left the window.
    func pointer(at point: CGPoint?, in window: UIWindow) {
        points[ObjectIdentifier(window)] = point
        follow(!points.isEmpty)
        look()
    }

    /// While the pointer is anywhere, looks again each time the main thread comes to rest, so a highlight keeps to its control
    /// when the control moves or something comes over it with the pointer held still.
    private func follow(_ on: Bool) {
        guard on != (observer != nil) else { return }
        if let observer {
            CFRunLoopObserverInvalidate(observer)
            self.observer = nil
            return
        }
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, .max) { _, _ in
            MainActor.assumeIsolated { HoverWatch.shared.look() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
    }

    func look() {
        var best: (spot: HoverSpotView, area: CGFloat)?
        for kept in spots {
            guard let spot = kept.spot, let window = spot.window, let point = points[ObjectIdentifier(window)], !spot.isHidden else { continue }
            let frame = spot.convert(spot.bounds, to: window)
            guard frame.contains(point) else { continue }
            let area = frame.width * frame.height
            if let best, best.area <= area { continue }
            guard let hit = window.hitTest(point, with: nil), spot.isDescendant(of: hit) else { continue }
            best = (spot, area)
        }
        let now = best?.spot
        guard now !== lit else { return }
        lit?.setLit(false)
        lit = now
        now?.setLit(true)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

/// The window's own hover recognizer, told apart from any other on it.
private final class HoverWatchRecognizer: UIHoverGestureRecognizer {}
