import SwiftUI

/// A card open on the page for ink: on what the lasso caught, or where bare paper was tapped or held to paste.
struct InkMenu: Equatable {
    /// What it opens beside, in the page view's points.
    var rect: CGRect
    /// Where in the page stack to paste. Nil on caught ink, which the card recolours, widens, cuts, copies, duplicates or deletes.
    var pastePoint: CGPoint?
    /// The clipboard holds a picture, not ink.
    var picture = false
    /// The clipboard holds a thing copied off a page, such as a text box.
    var object = false
    /// Opened by a finger on this page's bare paper: it pastes at `pastePoint`, if given, and selects the whole page.
    var page: UUID?
    /// The page has something Select All can take.
    var selectsAll = false
}

/// Where a pasted picture goes: on the page that was held, or on a page of its own beside it.
enum PicturePlacing {
    case here, pageBefore, pageAfter
}

/// Lies clear over the pages and hangs the ink's card where the page stack says the ink or the tap is.
struct InkCard: View {
    let session: EditorSession
    /// Kept while the card closes, so its rows stay as they were until it has gone.
    @State private var last: InkMenu?
    /// The same for how the ink looked, once it has been let go.
    @State private var look: InkLook?
    /// And for the shape that was picked up.
    @State private var shape: PickedShapeInfo?
    @Environment(LibraryStore.self) private var store

    var body: some View {
        Color.clear
            .cardMenu(title, isPresented: Binding(get: { session.inkMenu != nil }, set: { if !$0 { session.inkMenu = nil } }),
                      under: (session.inkMenu ?? last)?.rect ?? .zero,
                      above: (session.inkMenu ?? last).map { $0.page != nil || $0.pastePoint != nil } ?? false) { rows }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: session.inkMenu) { _, menu in if let menu { last = menu } }
            .onChange(of: session.inkLook, initial: true) { _, now in if let now { look = now } }
            .onChange(of: session.pickedShape, initial: true) { _, now in if session.inkMenu != nil || now != nil { shape = now } }
    }

    private var title: Text {
        let menu = session.inkMenu ?? last
        if menu?.page != nil { return Text("Page") }
        return menu?.picture == true ? Text("Picture") : Text("Ink")
    }

    @ViewBuilder
    private var rows: some View {
        if let menu = session.inkMenu ?? last, let page = menu.page {
            if let point = menu.pastePoint {
                if menu.object {
                    Button { session.canvas?.pasteItem(at: point) } label: { Label("Paste", systemImage: "doc.on.clipboard") }
                        .accessibilityIdentifier("editor.page.paste")
                } else if menu.picture {
                    Button { session.canvas?.pastePicture(at: point, placing: .here) } label: { Label("Paste Here", systemImage: "doc.on.clipboard") }
                        .accessibilityIdentifier("editor.page.paste")
                    Button { session.canvas?.pastePicture(at: point, placing: .pageBefore) } label: { Label("Paste as Page Before", systemImage: "arrow.up.doc") }
                    Button { session.canvas?.pastePicture(at: point, placing: .pageAfter) } label: { Label("Paste as Page After", systemImage: "arrow.down.doc") }
                } else {
                    Button { session.canvas?.pasteInk(at: point) } label: { Label("Paste", systemImage: "doc.on.clipboard") }
                        .accessibilityIdentifier("editor.page.paste")
                }
            }
            if menu.selectsAll {
                Button { session.canvas?.selectAll(onPage: page) } label: { Label("Select All", systemImage: "selection.pin.in.out") }
                    .accessibilityIdentifier("editor.page.selectAll")
            }
        } else if let menu = session.inkMenu ?? last, let point = menu.pastePoint, menu.picture {
            Button { session.canvas?.pastePicture(at: point, placing: .here) } label: { Label("Paste Here", systemImage: "doc.on.clipboard") }
                .accessibilityIdentifier("editor.picture.paste")
            Button { session.canvas?.pastePicture(at: point, placing: .pageBefore) } label: { Label("Paste as Page Before", systemImage: "arrow.up.doc") }
                .accessibilityIdentifier("editor.picture.pasteBefore")
            Button { session.canvas?.pastePicture(at: point, placing: .pageAfter) } label: { Label("Paste as Page After", systemImage: "arrow.down.doc") }
                .accessibilityIdentifier("editor.picture.pasteAfter")
        } else if let menu = session.inkMenu ?? last, let point = menu.pastePoint, menu.object {
            Button { session.canvas?.pasteItem(at: point) } label: { Label("Paste", systemImage: "doc.on.clipboard") }
                .accessibilityIdentifier("editor.item.paste")
        } else if let point = (session.inkMenu ?? last)?.pastePoint {
            Button { session.canvas?.pasteInk(at: point) } label: { Label("Paste", systemImage: "doc.on.clipboard") }
                .accessibilityIdentifier("editor.ink.paste")
        } else {
            let shape = session.inkMenu == nil ? self.shape : session.pickedShape
            if !session.document.isReadOnly, let look = session.inkLook ?? look {
                if let shape, shape.canRestyle { ShapeChoiceRow(session: session, chosen: shape.style) }
                InkColourRow(session: session, look: look)
                InkWidthRow(session: session, look: look)
                if shape != nil {
                    Button { session.canvas?.addTextToPickedShape() } label: { Label("Add Text", systemImage: "textformat") }
                        .accessibilityIdentifier("editor.shape.text")
                }
                MenuBreak()
            }
            Button { session.canvas?.cutInkSelection() } label: { Label("Cut", systemImage: "scissors") }
                .accessibilityIdentifier("editor.ink.cut")
            Button { session.canvas?.copyInkSelection() } label: { Label("Copy", systemImage: "doc.on.doc") }
                .accessibilityIdentifier("editor.ink.copy")
            Button { session.canvas?.duplicateInkSelection() } label: { Label("Duplicate", systemImage: "plus.square.on.square") }
                .accessibilityIdentifier("editor.ink.duplicate")
            Button(role: .destructive) { session.canvas?.deleteInkSelection() } label: { Label("Delete", systemImage: "trash") }
                .accessibilityIdentifier("editor.ink.delete")
            if !session.document.isReadOnly, AIFeatures.areAvailable, WolframHost.isSetUp {
                Button { convert(.check) } label: { Label("Check Maths", systemImage: "checkmark.seal") }
                    .accessibilityIdentifier("editor.ink.check")
            }
            ManiculeMenu(Text("More")) {
                if !session.document.isReadOnly {
                    ManiculeMenu(Text("Convert")) {
                        Button { convert(.text) } label: { Label("Text", systemImage: "text.viewfinder") }
                            .accessibilityIdentifier("editor.ink.convert.text")
                        if AIFeatures.areAvailable {
                            Button { convert(.math) } label: { Label("Math", systemImage: "function") }
                                .accessibilityIdentifier("editor.ink.convert.math")
                            Button { convert(.graph) } label: { Label("Graph", systemImage: "chart.xyaxis.line") }
                                .accessibilityIdentifier("editor.ink.convert.graph")
                            if WolframHost.isSetUp {
                                Button { convert(.compute) } label: { Label("Compute", systemImage: "sum") }
                                    .accessibilityIdentifier("editor.ink.convert.compute")
                                Button { convert(.check) } label: { Label("Check Maths", systemImage: "checkmark.seal") }
                                    .accessibilityIdentifier("editor.ink.convert.check")
                            }
                            Button { convert(.assumptions) } label: { Label("Assumptions", systemImage: "slider.horizontal.3") }
                                .accessibilityIdentifier("editor.ink.convert.assumptions")
                        }
                    } label: {
                        Label("Convert", systemImage: "wand.and.stars")
                    }
                    .accessibilityIdentifier("editor.ink.convert")
                    Button { session.canvas?.mirrorInkSelection(horizontally: true) } label: {
                        Label("Mirror Horizontally", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                    }
                    .accessibilityIdentifier("editor.ink.mirrorH")
                    Button { session.canvas?.mirrorInkSelection(horizontally: false) } label: {
                        Label("Mirror Vertically", systemImage: "arrow.up.and.down.righttriangle.up.righttriangle.down")
                    }
                    .accessibilityIdentifier("editor.ink.mirrorV")
                }
                Button(action: saveAsSticker) { Label("Save as Sticker", systemImage: "seal") }
                    .accessibilityIdentifier("editor.ink.sticker")
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
            .accessibilityIdentifier("editor.ink.more")
        }
    }

    /// Closes the card and has the editor turn the caught ink into text, maths or a graph.
    private func convert(_ kind: InkConversion) {
        session.inkMenu = nil
        session.inkConversion = kind
    }

    /// Keeps a picture of the caught ink among the user's own stickers, for any notebook's sticker drawer.
    private func saveAsSticker() {
        guard let picture = session.canvas?.pictureOfInkSelection(), let png = picture.pngData() else { return }
        let root = store.root
        session.inkMenu = nil
        Task {
            let saved = (try? await Task.detached(priority: .userInitiated) { try StickerShelf.add(png, to: root) }.value) != nil
            AccessibilityNotification.Announcement(saved ? String(localized: "Saved as sticker") : String(localized: "Couldn't save the sticker")).post()
        }
    }
}

/// The card's Shape row on a picked closed shape: what it is, opening a card of the shapes it can be turned into.
private struct ShapeChoiceRow: View {
    let session: EditorSession
    let chosen: ShapeChoice?

    private static let columns = Array(repeating: GridItem(.fixed(64), spacing: Space.x2), count: 3)

    var body: some View {
        ManiculeMenu(Text("Shape")) {
            LazyVGrid(columns: Self.columns, spacing: Space.x2) {
                ForEach(ShapeChoice.allCases) { style in
                    Button { session.canvas?.restylePickedShape(style) } label: {
                        Image(systemName: style.symbol)
                            .font(.title3)
                            .frame(width: 64, height: 44)
                            .foregroundStyle(Color.ink)
                            .background(Capsule().fill(style == chosen ? Color.accentColor.opacity(0.15) : Color.ink.opacity(0.05)))
                            .overlay { if style == chosen { Capsule().strokeBorder(Color.accentColor, lineWidth: 1.5) } }
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(style.displayName))
                    .accessibilityAddTraits(style == chosen ? .isSelected : [])
                    .accessibilityIdentifier("editor.shape.\(style.rawValue)")
                }
            }
            .padding(Space.x3)
        } label: {
            Label {
                HStack(spacing: Space.x2) {
                    Text("Shape").lineLimit(1)
                    Spacer(minLength: Space.x2)
                    if let chosen { Image(systemName: chosen.symbol).foregroundStyle(Color.textSecondary) }
                }
            } icon: {
                Image(systemName: "square.on.circle")
            }
        }
        .accessibilityLabel(Text("Shape"))
        .accessibilityValue(Text(chosen?.displayName ?? ""))
        .accessibilityIdentifier("editor.shape.style")
    }
}
