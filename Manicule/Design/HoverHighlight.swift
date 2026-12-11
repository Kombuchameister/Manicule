import SwiftUI
import UIKit

enum HoverTipContent: Equatable {
    case localized(LocalizedStringKey)
    case verbatim(String)

    @ViewBuilder
    func makeView() -> some View {
        switch self {
        case .localized(let key): Text(key)
        case .verbatim(let text): Text(verbatim: text)
        }
    }
}

extension EnvironmentValues {
    @Entry var hoverTip: HoverTipContent? = nil
    @Entry var hoverTipDisabled = false
}

extension View {
    /// Supplies a short flag label shown after hovering over this control with a pointer or Apple Pencil.
    func hoverTip(_ title: LocalizedStringKey) -> some View {
        environment(\.hoverTip, .localized(title))
    }

    /// Supplies a verbatim short flag label shown after hovering over this control with a pointer or Apple Pencil.
    func hoverTip(_ title: String) -> some View {
        environment(\.hoverTip, .verbatim(title))
    }

    /// Suppresses hover tip flags for descendant controls (for example when full text labels are already shown).
    func hoverTipDisabled(_ disabled: Bool = true) -> some View {
        environment(\.hoverTipDisabled, disabled)
    }

    /// The highlight a pointer or a Pencil held over the screen puts on a control, drawn in `shape` in the control's own frame.
    ///
    /// It stands in for the system's `.hoverEffect(.highlight)`, which was left up after the Pencil had gone, under a camera or a
    /// sheet that covered its control, and where its control had stood before the bar moved it. This one is drawn by the control
    /// itself, so it moves with it, and is lit only while the pointer is over the control and nothing covers it.
    ///
    /// `behind` puts it under the control, for one whose colour is what it shows, such as an ink blot.
    func hoverPlate(_ shape: some Shape = Rectangle(), behind: Bool = false, tip: (() -> AnyView)? = nil) -> some View {
        modifier(HoverPlate(shape: shape, behind: behind, tip: tip))
    }

    /// `hoverPlate` with a short localized hover flag title.
    func hoverPlate(_ shape: some Shape = Rectangle(), behind: Bool = false, tip title: LocalizedStringKey) -> some View {
        modifier(HoverPlate(shape: shape, behind: behind, tip: { AnyView(Text(title)) }))
    }
}

private struct HoverPlate<S: Shape>: ViewModifier {
    let shape: S
    let behind: Bool
    let tip: (() -> AnyView)?
    @State private var lit = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var scheme
    @Environment(\.hoverTip) private var envTip
    @Environment(\.hoverTipDisabled) private var tipDisabled

    func body(content: Content) -> some View {
        let effectiveTip: (() -> AnyView)? = tipDisabled ? nil : (envTip.map { value in { AnyView(value.makeView()) } } ?? tip)
        // The Mac draws no highlight under its pointer.
        if Device.isMac {
            content
        } else {
            content
                .background { if behind { plate } }
                .overlay { if !behind { plate } }
                .background { HoverSpot(lit: $lit, isEnabled: isEnabled, tip: effectiveTip).accessibilityHidden(true) }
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
    let isEnabled: Bool
    let tip: (() -> AnyView)?

    func makeUIView(context: Context) -> HoverSpotView {
        let spot = HoverSpotView()
        spot.isUserInteractionEnabled = false
        spot.isEnabled = isEnabled
        spot.tip = tip
        return spot
    }

    func updateUIView(_ spot: HoverSpotView, context: Context) {
        let binding = $lit
        spot.light = { on in if binding.wrappedValue != on { binding.wrappedValue = on } }
        spot.tip = tip
        if spot.isEnabled != isEnabled {
            spot.isEnabled = isEnabled
            HoverWatch.shared.spotUpdated(spot)
        }
        // Lit before it was told whom to tell.
        if spot.isLit != lit { DispatchQueue.main.async { if binding.wrappedValue != spot.isLit { binding.wrappedValue = spot.isLit } } }
    }
}

/// The place a control's highlight may be lit, kept in step with the pointer by `HoverWatch`.
final class HoverSpotView: UIView {
    var light: ((Bool) -> Void)?
    var tip: (() -> AnyView)?
    var isEnabled = true
    fileprivate(set) var isLit = false

    fileprivate func setLit(_ on: Bool) {
        guard on != isLit else { return }
        isLit = on
        light?(on)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            setLit(false)
            HoverWatch.shared.spotRemoved(self)
        }
        HoverWatch.shared.join(self)
    }
}

/// Compact flag floating beside a hovered control after a brief dwell.
private struct HoverTipFlag: View {
    let content: AnyView
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        content
            .font(.caption.weight(.medium))
            .foregroundStyle(Color.ink)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.board, in: RoundedRectangle.plate)
            .overlay { RoundedRectangle.plate.strokeBorder(Color.hairline, lineWidth: 1) }
            .shadow(color: Elevation.shade(dark).opacity(dark ? 0.45 : 0.16), radius: 6, y: 3)
            .shadow(color: Elevation.shade(dark).opacity(dark ? 0.35 : 0.10), radius: 0.5, y: 0.5)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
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

    /// Dwell before a flag appears on a newly hovered control, and shorter delay when gliding from an already flagged control.
    var tipDelay: TimeInterval = 1.2
    var switchTipDelay: TimeInterval = 0.25
    var tipChainWindow: TimeInterval = 0.45

    private(set) weak var shownTipSpot: HoverSpotView?
    var shownTipFrame: CGRect? { tipHost?.view.superview != nil ? tipHost?.view.frame : nil }

    private struct Kept { weak var spot: HoverSpotView? }
    private var spots: [Kept] = []
    private var points: [ObjectIdentifier: CGPoint] = [:]
    private weak var lit: HoverSpotView?
    private var observer: CFRunLoopObserver?
    private var tipTimer: Timer?
    private var lastTipDismissedAt: Date?
    private var tipHost: UIHostingController<AnyView>?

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
        if point == nil, points.isEmpty {
            lastTipDismissedAt = nil
            hideTip(recordChain: false)
        }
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
        if now === lit {
            if let spot = shownTipSpot, spot === now {
                if !spot.isEnabled || spot.tip == nil {
                    hideTip(recordChain: false)
                } else if let host = tipHost, let window = spot.window {
                    let frame = Self.tooltipFrame(
                        anchor: spot.convert(spot.bounds, to: window),
                        tipSize: host.view.frame.size,
                        in: window.bounds,
                        safeArea: window.safeAreaInsets
                    )
                    if host.view.frame != frame { host.view.frame = frame }
                }
            }
            return
        }
        lit?.setLit(false)
        lit = now
        now?.setLit(true)
        scheduleTip(for: now)
    }

    func spotUpdated(_ spot: HoverSpotView) {
        guard spot === lit else { return }
        if !spot.isEnabled || spot.tip == nil {
            hideTip(recordChain: false)
        } else if shownTipSpot == nil, tipTimer == nil {
            scheduleTip(for: spot)
        }
    }

    func spotRemoved(_ spot: HoverSpotView) {
        if spot === shownTipSpot || spot === lit {
            hideTip(recordChain: false)
        }
    }

    private func scheduleTip(for spot: HoverSpotView?) {
        tipTimer?.invalidate()
        tipTimer = nil
        let wasShowing = shownTipSpot != nil
        if shownTipSpot !== spot {
            hideTip(recordChain: wasShowing)
        }
        guard let spot, spot.isEnabled, spot.tip != nil, spot.window != nil else { return }
        let chained = lastTipDismissedAt.map { Date.now.timeIntervalSince($0) <= tipChainWindow } ?? false
        let delay = chained ? switchTipDelay : tipDelay
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self, weak spot] _ in
            MainActor.assumeIsolated {
                guard let self, let spot else { return }
                self.showTip(for: spot)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        tipTimer = timer
    }

    private func showTip(for spot: HoverSpotView) {
        tipTimer = nil
        guard spot === lit, spot.isEnabled, let window = spot.window, let makeTip = spot.tip else { return }

        let wrapped = AnyView(HoverTipFlag(content: makeTip()))
        let host: UIHostingController<AnyView>
        if let existing = tipHost {
            existing.rootView = wrapped
            host = existing
        } else {
            let created = UIHostingController(rootView: wrapped)
            created.sizingOptions = [.intrinsicContentSize]
            created.view.backgroundColor = .clear
            created.view.isUserInteractionEnabled = false
            created.view.accessibilityElementsHidden = true
            tipHost = created
            host = created
        }

        host.view.invalidateIntrinsicContentSize()
        let maxWidth = max(80, min(window.bounds.width - 16, 260))
        let size = host.sizeThatFits(in: CGSize(width: maxWidth, height: 60))
        guard size.width > 1, size.height > 1 else { return }

        let anchor = spot.convert(spot.bounds, to: window)
        let frame = Self.tooltipFrame(anchor: anchor, tipSize: size, in: window.bounds, safeArea: window.safeAreaInsets)
        host.view.frame = frame
        if host.view.superview !== window {
            window.addSubview(host.view)
        }
        window.bringSubviewToFront(host.view)
        shownTipSpot = spot

        if UIAccessibility.isReduceMotionEnabled {
            host.view.alpha = 1
        } else {
            host.view.alpha = 0
            UIView.animate(withDuration: 0.14, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
                host.view.alpha = 1
            }
        }
    }

    private func hideTip(recordChain: Bool) {
        tipTimer?.invalidate()
        tipTimer = nil
        if shownTipSpot != nil {
            lastTipDismissedAt = recordChain ? .now : nil
        }
        shownTipSpot = nil
        tipHost?.view.removeFromSuperview()
    }

    /// Places a flag above `anchor` when there is room, flipping below near the top bar, or to the side for vertical rails.
    static func tooltipFrame(anchor: CGRect, tipSize: CGSize, in bounds: CGRect, safeArea: UIEdgeInsets) -> CGRect {
        let gap: CGFloat = 8
        let margin: CGFloat = 8
        let minX = bounds.minX + safeArea.left + margin
        let maxX = max(minX, bounds.maxX - safeArea.right - margin - tipSize.width)
        let minY = bounds.minY + safeArea.top + margin
        let maxY = max(minY, bounds.maxY - safeArea.bottom - margin - tipSize.height)

        let inMiddleBand = anchor.minY > bounds.minY + safeArea.top + 60 && anchor.maxY < bounds.maxY - safeArea.bottom - 60
        let onLeadingRail = anchor.minX - (bounds.minX + safeArea.left) < 24 && anchor.height <= 56 && inMiddleBand
        let onTrailingRail = (bounds.maxX - safeArea.right) - anchor.maxX < 24 && anchor.height <= 56 && inMiddleBand

        if onLeadingRail {
            let x = min(maxX, anchor.maxX + gap)
            let y = min(max(anchor.midY - tipSize.height / 2, minY), maxY)
            return CGRect(origin: CGPoint(x: x, y: y), size: tipSize)
        }
        if onTrailingRail {
            let x = max(minX, anchor.minX - gap - tipSize.width)
            let y = min(max(anchor.midY - tipSize.height / 2, minY), maxY)
            return CGRect(origin: CGPoint(x: x, y: y), size: tipSize)
        }

        let x = min(max(anchor.midX - tipSize.width / 2, minX), maxX)
        let aboveY = anchor.minY - gap - tipSize.height
        if aboveY >= minY {
            return CGRect(origin: CGPoint(x: x, y: aboveY), size: tipSize)
        }
        let belowY = min(max(anchor.maxY + gap, minY), maxY)
        return CGRect(origin: CGPoint(x: x, y: belowY), size: tipSize)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

/// The window's own hover recognizer, told apart from any other on it.
private final class HoverWatchRecognizer: UIHoverGestureRecognizer {}
