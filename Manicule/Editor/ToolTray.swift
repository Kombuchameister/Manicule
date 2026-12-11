import SwiftUI
import PencilKit

/// The side of the editor the tool tray keeps to, as Notability's toolbar does: chosen in Settings, or by dragging the
/// tray's grip towards an edge, where it snaps.
enum TrayEdge: String, CaseIterable, Identifiable {
    case top, bottom, leading, trailing

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .top: String(localized: "Top")
        case .bottom: String(localized: "Bottom")
        case .leading: String(localized: "Left")
        case .trailing: String(localized: "Right")
        }
    }

    /// Down the left or right side the tray is a column.
    var isVertical: Bool { self == .leading || self == .trailing }
    var edge: Edge {
        switch self {
        case .top: .top
        case .bottom: .bottom
        case .leading: .leading
        case .trailing: .trailing
        }
    }
    var alignment: Alignment {
        switch self {
        case .top: .top
        case .bottom: .bottom
        case .leading: .leading
        case .trailing: .trailing
        }
    }

    static let initial = TrayEdge.top
    static var current: TrayEdge {
        UserDefaults.standard.string(forKey: SettingsKey.toolTrayEdge).flatMap(TrayEdge.init(rawValue:)) ?? initial
    }

    /// The edge nearest `point` in a space `size` big: where a dragged tray snaps to.
    static func nearest(to point: CGPoint, in size: CGSize) -> TrayEdge {
        let distances: [(TrayEdge, CGFloat)] = [(.top, point.y), (.bottom, size.height - point.y),
                                                (.leading, point.x), (.trailing, size.width - point.x)]
        return distances.min { $0.1 < $1.1 }?.0 ?? initial
    }

}

/// What dragging the tray's grip does: the tray follows the finger, then snaps to the nearest edge.
struct TrayMove {
    var changed: (CGSize) -> Void
    var ended: (CGPoint) -> Void
    var place: (TrayEdge) -> Void
}

/// The tools, on one board at the foot of the editor: the pens with their inks, the eraser, the lasso, and the
/// shortcuts chosen to stand beside them. It floats over the desk and takes nothing from the page's width; the page
/// stack leaves room under the last page for it.
struct ToolTray: View {
    let session: EditorSession
    /// The width of the pane the tray stands in.
    let room: CGFloat
    /// Down the vertical bar of an iPhone Duo the tray is a column of the pens, the eraser and the lasso.
    var vertical = false
    /// Along the band across the top of an opened iPhone Duo held upright it is the same, in a row.
    var inBand = false
    /// The editor's side the board keeps to; down the left or right it is a column.
    var edge = TrayEdge.bottom
    /// Dragging the grip moves the board to another side; without it there is no grip.
    var move: TrayMove?
    let use: (ToolExtra) -> Void
    @State private var toolbox = Toolbox.shared
    @State private var hidden: Edge.Set = []
    @State private var editing: UUID?
    @State private var editingEraser = false
    @State private var editingLasso = false
    @State private var customising = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let height: CGFloat = 48
    /// What is left under the tray, above the home indicator's margin or the zoom window.
    static let gap = Space.x2
    static let slot: CGFloat = 38
    static let button: CGFloat = 44
    private static let inset = Space.x2
    private static let rule: CGFloat = 17
    private static let margin = Space.x4
    private static let fade: CGFloat = 20

    /// How a tray is shared out: the width its pens get, in which they scroll if it is short, and how many shortcuts show.
    struct Plan: Equatable {
        var pens: CGFloat
        var extras: Int
    }

    /// The eraser, the lasso and the customise menu always show. Shortcuts give way, the last first, until three pens fit.
    static func plan(pens: Int, extras: Int, room: CGFloat) -> Plan {
        let need: CGFloat = CGFloat(pens + (pens < ToolShelf.limit ? 1 : 0)) * slot
        let fixed: CGFloat = button * 3 + rule * 2 + inset * 2
        let space: CGFloat = room - margin * 2 - fixed
        var shown = extras
        while shown > 0, space - CGFloat(shown) * button < min(need, slot * 3) { shown -= 1 }
        return Plan(pens: max(min(need, space - CGFloat(shown) * button), slot), extras: shown)
    }

    /// The strip of shapes keeps within the pane while the tray does, its buttons narrowing as far as their wells when they must.
    static func shapeButton(room: CGFloat) -> CGFloat {
        min(button, max(ToolSwatch.side, (room - margin * 2 - rule - inset * 2) / CGFloat(ShapeKind.allCases.count + 1)))
    }

    var body: some View {
        if vertical { column } else if inBand { row } else { tray }
    }

    /// Swatches and the new-pen well stand turned in any column.
    private var turned: Bool { vertical || edge.isVertical }

    /// The pens scroll when the column is too short for them all.
    private var column: some View {
        let pens = toolbox.shelf.usable
        let rows = CGFloat(pens.count + (toolbox.shelf.isFull ? 0 : 1))
        return VStack(spacing: 0) {
            penRow(pens, axis: .vertical)
                .frame(maxHeight: rows * Self.slot)
                .mask { edgeFade(true, axis: .vertical) }
            Rectangle().fill(Color.hairline).frame(width: 24, height: 1).padding(.vertical, Space.x1)
            eraserButton
            lassoButton
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Tools"))
        .accessibilityIdentifier("editor.tools.tray")
    }

    /// The pens scroll when the band leaves too little room for them all.
    private var row: some View {
        let pens = toolbox.shelf.usable
        let slots = CGFloat(pens.count + (toolbox.shelf.isFull ? 0 : 1))
        return HStack(spacing: 0) {
            penRow(pens)
                .frame(maxWidth: slots * Self.slot)
                .frame(height: Self.button)
                .mask { edgeFade(true) }
            rule
            eraserButton
            lassoButton
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Tools"))
        .accessibilityIdentifier("editor.tools.tray")
    }

    @ViewBuilder
    private var tray: some View {
        let pens = toolbox.shelf.usable
        let extras = ToolExtra.allCases.filter(toolbox.extras.contains)
        let sideways = edge.isVertical
        let plan = Self.plan(pens: pens.count, extras: extras.count, room: room - (move == nil ? 0 : Self.grip))
        // Pens that all fit have no edge to fade at, whatever the scroll view last said: its word on a first
        // layout, when the tray has no width yet, isn't always taken back.
        let scrolls = plan.pens < CGFloat(pens.count + (toolbox.shelf.isFull ? 0 : 1)) * Self.slot - 0.5
        (sideways ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))) {
            if let move { grip(move) }
            penRow(pens, axis: sideways ? .vertical : .horizontal)
                .frame(width: sideways ? Self.button : plan.pens, height: sideways ? plan.pens : Self.button)
                .mask { edgeFade(scrolls, axis: sideways ? .vertical : .horizontal) }
            rule
            eraserButton
            lassoButton
            rule
            ForEach(extras.prefix(plan.extras)) { extraButton($0) }
            customiseButton
        }
        .padding(sideways ? .vertical : .horizontal, Self.inset)
        .frame(width: sideways ? Self.height : nil, height: sideways ? nil : Self.height)
        .board(in: RoundedRectangle.bar)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Tools"))
        .accessibilityIdentifier("editor.tools.tray")
        .modifier(ShapeStripBeside(edge: edge) {
            if toolbox.shape != nil {
                ShapeStrip(session: session, toolbox: toolbox, button: Self.shapeButton(room: room), axis: sideways ? .vertical : .horizontal)
                    .transition(.opacity)
            }
        })
        .animation(Motion.adaptive(Motion.standard, reduceMotion: reduceMotion), value: toolbox.shape == nil)
    }

    /// How long the grip is along the tray.
    static let grip: CGFloat = 24

    /// Drag it and the tray follows, then snaps to the nearest edge. VoiceOver moves it with actions.
    private func grip(_ move: TrayMove) -> some View {
        let sideways = edge.isVertical
        return Image(systemName: "ellipsis")
            .font(.system(size: 15, weight: .bold))
            .rotationEffect(.degrees(sideways ? 0 : 90))
            .foregroundStyle(Color.textSecondary)
            .frame(width: sideways ? Self.button : Self.grip, height: sideways ? Self.grip : Self.button)
            .contentShape(Rectangle())
            .hoverPlate(RoundedRectangle.plate.inset(by: 1), behind: true, tip: "Move Tools")
            // In the window's space: the tray moves under the finger, so its own space would move with it.
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { move.changed($0.translation) }
                .onEnded { move.ended($0.location) })
            .accessibilityElement()
            .accessibilityLabel(Text("Move Tools"))
            .accessibilityValue(Text(edge.displayName))
            .accessibilityActions {
                ForEach(TrayEdge.allCases.filter { $0 != edge }) { other in
                    Button("Move to \(other.displayName)") { move.place(other) }
                }
            }
            .accessibilityIdentifier("editor.tools.grip")
    }

    /// The pens fade out at an end they run on past.
    private func edgeFade(_ scrolls: Bool, axis: Axis = .horizontal) -> some View {
        let across = axis == .horizontal
        let start = scrolls && hidden.contains(across ? .leading : .top), end = scrolls && hidden.contains(across ? .trailing : .bottom)
        return (across ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))) {
            LinearGradient(colors: [.black.opacity(start ? 0 : 1), .black], startPoint: across ? .leading : .top, endPoint: across ? .trailing : .bottom)
                .frame(width: across ? Self.fade : nil, height: across ? nil : Self.fade)
            Color.black
            LinearGradient(colors: [.black, .black.opacity(end ? 0 : 1)], startPoint: across ? .leading : .top, endPoint: across ? .trailing : .bottom)
                .frame(width: across ? Self.fade : nil, height: across ? nil : Self.fade)
        }
    }

    private var rule: some View {
        let sideways = edge.isVertical && !vertical && !inBand
        return Rectangle().fill(Color.hairline)
            .frame(width: sideways ? 24 : 1, height: sideways ? 1 : 24)
            .padding(sideways ? .vertical : .horizontal, Space.x2)
    }

    // MARK: Pens

    private func penRow(_ pens: [ToolPreset], axis: Axis = .horizontal) -> some View {
        let layout = axis == .horizontal ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        return ScrollViewReader { proxy in
            ScrollView(axis == .horizontal ? .horizontal : .vertical) {
                layout {
                    ForEach(Array(pens.enumerated()), id: \.element.id) { index, pen in
                        penButton(pen, at: index, of: pens.count).id(pen.id)
                    }
                    if !toolbox.shelf.isFull {
                        Button(action: addPen) { Label("New Pen", systemImage: "plus") }
                            .buttonStyle(NewPenButtonStyle(turned: turned))
                            .accessibilityHint(Text("Adds a pen like the one in hand, in another colour"))
                            .accessibilityIdentifier("editor.tools.add")
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize, axes: axis == .horizontal ? .horizontal : .vertical)
            .scrollIndicators(.hidden)
            .onScrollGeometryChange(for: Edge.Set.self) { geometry in
                // A tray with no width yet has no edges to report. The column and the band's row always have their room.
                guard room > 0 || inBand || vertical else { return [] }
                if axis == .vertical {
                    let y = geometry.contentOffset.y, end = geometry.contentSize.height - geometry.containerSize.height
                    return (y > 1 ? Edge.Set.top : []).union(y < end - 1 ? .bottom : [])
                }
                let x = geometry.contentOffset.x, end = geometry.contentSize.width - geometry.containerSize.width
                return (x > 1 ? Edge.Set.leading : []).union(x < end - 1 ? .trailing : [])
            } action: { _, edges in hidden = edges }
            .onChange(of: toolbox.choice) { _, choice in
                guard case .pen(let id) = choice else { return }
                withAnimation(Motion.adaptive(Motion.standard, reduceMotion: reduceMotion)) { proxy.scrollTo(id) }
            }
            .onChange(of: pens.map(\.id)) {
                guard case .pen(let id) = toolbox.choice else { return }
                withAnimation(Motion.adaptive(Motion.standard, reduceMotion: reduceMotion)) { proxy.scrollTo(id) }
            }
        }
    }

    private func penButton(_ pen: ToolPreset, at index: Int, of count: Int) -> some View {
        let inHand = toolbox.choice == .pen(pen.id)
        // The pen in hand opens; any other is taken up.
        return Button { if inHand { editing = pen.id } else { take(.pen(pen.id), named: pen.name) } } label: {
            ToolSwatch(preset: pen, inUse: inHand, onDark: session.inkIsLight, turned: session.paperIsNight)
        }
        .buttonStyle(ToolSwatchButtonStyle(turned: turned))
        .hoverTip(pen.name)
        .panel("Pen Options", isPresented: Binding(get: { editing == pen.id }, set: { if !$0, editing == pen.id { editing = nil } })) {
            ScrollView { PenOptions(id: pen.id, toolbox: toolbox, onDark: session.inkIsLight, turned: session.paperIsNight) { remove(pen) } }
                .scrollBounceBehavior(.basedOnSize)
        }
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.4).onEnded { _ in change(pen) })
        .accessibilityLabel(Text(pen.name))
        .accessibilityValue(pen.opacity < 1 ? Text("Width \(pen.width.formatted(.number.precision(.fractionLength(0...1)))), opacity \(pen.opacityName)")
                                            : Text("Width \(pen.width.formatted(.number.precision(.fractionLength(0...1))))"))
        .accessibilityAddTraits(inHand ? .isSelected : [])
        .accessibilityActions {
            Button("Change Pen") { change(pen) }
            if index > 0 { Button(turned ? "Move Up" : "Move Left") { toolbox.shelf.move(pen.id, by: -1) } }
            if index < count - 1 { Button(turned ? "Move Down" : "Move Right") { toolbox.shelf.move(pen.id, by: 1) } }
            if count > 1 { Button("Remove") { remove(pen) } }
        }
        .accessibilityShowsLargeContentViewer { Label(pen.name, systemImage: pen.symbol) }
        .accessibilityIdentifier("editor.tools.\(index + 1)")
    }

    private func take(_ choice: ToolChoice, named name: String) {
        toolbox.take(choice)
        UISelectionFeedbackGenerator().selectionChanged()
        AccessibilityNotification.Announcement(name).post()
    }

    /// Takes a pen up and opens its options, where it is also moved along the tray or taken off it.
    private func change(_ pen: ToolPreset) {
        guard editing != pen.id else { return }
        toolbox.take(.pen(pen.id))
        UISelectionFeedbackGenerator().selectionChanged()
        editing = pen.id
    }

    /// The new pen opens, so its colour can be chosen straight away.
    private func addPen() {
        guard let id = toolbox.addPen() else { return }
        UISelectionFeedbackGenerator().selectionChanged()
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            editing = id
        }
    }

    private func remove(_ pen: ToolPreset) {
        if editing == pen.id { editing = nil }
        toolbox.removePen(pen.id)
        AccessibilityNotification.Announcement(String(localized: "\(pen.name) removed from the tools")).post()
    }

    // MARK: Eraser, lasso and shortcuts

    private var eraserButton: some View {
        let inHand = toolbox.choice == .eraser
        return Button { if inHand { editingEraser = true } else { take(.eraser, named: String(localized: "Eraser")) } } label: {
            Label("Eraser", systemImage: "eraser")
        }
        .buttonStyle(TrayIconStyle(isOn: inHand))
        .panel("Eraser", isPresented: $editingEraser) {
            ScrollView { EraserOptions(toolbox: toolbox) }
                .scrollBounceBehavior(.basedOnSize)
        }
        .accessibilityValue(toolbox.eraser.highlighterOnly ? Text("\(toolbox.eraser.kind.displayName), Highlighter Only") : Text(toolbox.eraser.kind.displayName))
        .accessibilityAddTraits(inHand ? .isSelected : [])
        .accessibilityIdentifier("editor.tools.eraser")
    }

    private var lassoButton: some View {
        let inHand = toolbox.choice == .lasso
        return Button { if inHand { editingLasso = true } else { take(.lasso, named: String(localized: "Lasso")) } } label: {
            Label("Lasso", systemImage: toolbox.lassoShape.symbol)
        }
            .buttonStyle(TrayIconStyle(isOn: inHand))
            .panel("Lasso", isPresented: $editingLasso) { LassoOptions(toolbox: toolbox) }
            .accessibilityValue(Text(toolbox.lassoShape.displayName))
            .accessibilityAddTraits(inHand ? .isSelected : [])
            .accessibilityIdentifier("editor.tools.lasso")
    }

    private func extraButton(_ extra: ToolExtra) -> some View {
        let isOn = toolbox.isOn(extra, zoomWindowOpen: session.isZoomWindowOpen)
        return Button { use(extra) } label: { Label(extra.title, systemImage: extra.symbol) }
            .buttonStyle(TrayIconStyle(isOn: isOn))
            .accessibilityAddTraits(isOn ? .isSelected : [])
            .accessibilityIdentifier("editor.tools.extra.\(extra.rawValue)")
    }

    private var customiseButton: some View {
        Button { customising = true } label: { Label("Customise Tools", systemImage: "slider.horizontal.3") }
            .buttonStyle(TrayIconStyle(isOn: customising))
            .panel("Customise Tools", isPresented: $customising) {
                ScrollView { ShortcutOptions(toolbox: toolbox) }
                    .scrollBounceBehavior(.basedOnSize)
            }
            .accessibilityIdentifier("editor.tools.customise")
    }
}

/// The shapes a drag on the page draws, on a strip over the tray, with Undo at its end. The shape picked wears the
/// frame the tool in hand does. Beside an iPhone Duo's rail it is a column.
struct ShapeStrip: View {
    let session: EditorSession
    let toolbox: Toolbox
    var button = ToolTray.button
    var axis = Axis.horizontal

    var body: some View {
        let across = axis == .horizontal
        (across ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))) {
            ForEach(ShapeKind.allCases) { kind in
                let chosen = toolbox.shape == kind
                Button { pick(kind) } label: { Label(kind.title, systemImage: kind.symbol) }
                    .buttonStyle(TrayIconStyle(isOn: chosen, width: button))
                    .accessibilityAddTraits(chosen ? .isSelected : [])
                    .accessibilityIdentifier("editor.tools.shape.\(kind.rawValue)")
            }
            Rectangle().fill(Color.hairline).frame(width: across ? 1 : 24, height: across ? 24 : 1).padding(across ? .horizontal : .vertical, Space.x2)
            Button { session.document.undoManager.undo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                .buttonStyle(TrayIconStyle(width: button))
                .disabled(!session.canUndo)
                .accessibilityIdentifier("editor.tools.shapes.undo")
        }
        .padding(across ? .horizontal : .vertical, Space.x2)
        .frame(width: across ? nil : ToolTray.height, height: across ? ToolTray.height : nil)
        .board(in: RoundedRectangle.bar)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Shapes"))
        .accessibilityIdentifier("editor.tools.shapes")
    }

    private func pick(_ kind: ShapeKind) {
        guard toolbox.shape != kind else { return }
        toolbox.pick(kind)
        UISelectionFeedbackGenerator().selectionChanged()
        AccessibilityNotification.Announcement(kind.title).post()
    }
}

private struct NewPenButtonStyle: ButtonStyle {
    var turned = false

    func makeBody(configuration: Configuration) -> some View {
        Icon(configuration: configuration, turned: turned)
    }

    private struct Icon: View {
        let configuration: Configuration
        let turned: Bool
        @Environment(\.accessibilityShowBorders) private var showBorders

        /// An empty label waiting for a pen, so it isn't taken for the bar's Add.
        var body: some View {
            configuration.label
                .labelStyle(.iconOnly)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.ink)
                .frame(width: ToolSwatch.side, height: ToolSwatch.side)
                .background { if configuration.isPressed || showBorders { ToolSwatch.shape.fill(Color.well) } }
                .overlay {
                    ToolSwatch.shape.strokeBorder(Color.ink.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                }
                .hoverPlate(ToolSwatch.shape, tip: { AnyView(configuration.label.labelStyle(.titleOnly)) })
                .frame(width: turned ? ToolTray.button : ToolTray.slot, height: turned ? ToolTray.slot : ToolTray.button)
                .contentShape(Rectangle())
                .accessibilityShowsLargeContentViewer { configuration.label.labelStyle(.titleAndIcon) }
        }
    }
}

/// The strip of shapes stands off the tray on the side away from the edge the tray keeps to.
private struct ShapeStripBeside<Strip: View>: ViewModifier {
    let edge: TrayEdge
    @ViewBuilder let strip: () -> Strip

    func body(content: Content) -> some View {
        switch edge {
        case .bottom:
            content.overlay(alignment: .top) { strip().alignmentGuide(.top) { $0[.bottom] + Space.x2 } }
        case .top:
            content.overlay(alignment: .bottom) { strip().alignmentGuide(.bottom) { $0[.top] - Space.x2 } }
        case .leading:
            content.overlay(alignment: .trailing) { strip().alignmentGuide(.trailing) { $0[.leading] - Space.x2 } }
        case .trailing:
            content.overlay(alignment: .leading) { strip().alignmentGuide(.leading) { $0[.trailing] + Space.x2 } }
        }
    }
}
