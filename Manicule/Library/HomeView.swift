import SwiftUI
import SwiftData

/// Home, at the top of the library: today's date, a row of cards that start something new, and Ask Your Notes as a
/// chat that fills the rest of the page. The question field stays at the foot of the page while the answers scroll.
/// Where the AI features are off, as on the Mac, the desk's cards stand in for the chat.
struct HomeView: View {
    let chat: NotesChat
    let zoomNamespace: Namespace.ID
    let onOpenPage: (NotebookRecord, UUID?) -> Void
    let onOpenZoomed: (NotebookRecord, UUID?, String) -> Void
    let onCreate: () -> Void
    let onQuickNote: () -> Void
    let onWhiteboard: () -> Void
    let onRecord: () -> Void
    let onToday: () -> Void
    let onImportPDF: () -> Void
    let onScan: () -> Void

    @Environment(AppModel.self) private var app: AppModel?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Query(filter: #Predicate<NotebookRecord> { $0.deletedAt == nil }) private var records: [NotebookRecord]
    @State private var draft = ""
    /// The height the page shows, and how much of it the heading and cards take, so the chat can fill what is left.
    @State private var pageHeight: CGFloat = 0
    @State private var topHeight: CGFloat = 0

    private var notebooks: [NotesRetrieval.Notebook] {
        records.filter { !$0.isTrashed && (!$0.isLocked || NotebookLock.shared.isUnlocked($0.id)) }
            .sorted(by: .modified)
            .map { (id: $0.id, title: $0.title.orUntitled, edited: Optional($0.modifiedAt)) }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: Space.x8) {
                    VStack(alignment: .leading, spacing: Space.x6) {
                        HomeHeading(count: records.count(where: { !$0.isTrashed }), onOpenPage: { onOpenPage($0, $1) })
                        HomeActions(actions: actions)
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { topHeight = $0 }
                    if AIFeatures.areAvailable {
                        chatSection
                    } else {
                        DeskCards(records: records.filter { !$0.isTrashed }, zoomNamespace: zoomNamespace) { onOpenZoomed($0, $1, $2) }
                    }
                }
                .padding(.horizontal, Space.x8)
                .padding(.top, Space.x4)
                .padding(.bottom, Space.x6)
                .frame(maxWidth: 1080, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pageHeight = $0 }
            .onChange(of: chat.turns.count) { _, _ in
                guard let last = chat.turns.last else { return }
                withAnimation(Motion.adaptive(Motion.standard, reduceMotion: reduceMotion)) { proxy.scrollTo(last.id, anchor: .top) }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if AIFeatures.areAvailable { composer }
            }
        }
        .background(Color.paper)
        .navigationTitle("Home")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarTitleDisplayMode(.inline)
        .barGround(.paper)
        .toolbar {
            if let sync = app?.sync, !sync.news.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    SyncNoticeButton(sync: sync) { onOpenPage($0, nil) }
                }
                .boardBackground()
            }
        }
        .overlay(alignment: .top) { if let sync = app?.sync, sync.isEnabled { SyncThread(sync: sync) } }
        // The library comes in after Home is first drawn, and its notes are read again as notebooks change.
        .task(id: notebooks.map { "\($0.id)\($0.edited?.timeIntervalSinceReferenceDate ?? 0)" }.joined()) {
            guard AIFeatures.areAvailable else { return }
            chat.update(notebooks: notebooks)
            await chat.load()
        }
    }

    /// The ways to start something, in the order the New menu has them, and today's page.
    private var actions: [HomeAction] {
        var actions = [
            HomeAction(id: "notebook", title: String(localized: "New Notebook"), symbol: "book.closed", isPrimary: true, run: onCreate),
            HomeAction(id: "quickNote", title: String(localized: "Quick Note"), symbol: "square.and.pencil", run: onQuickNote),
            HomeAction(id: "record", title: String(localized: "Record Audio"), symbol: "mic", run: onRecord),
            HomeAction(id: "import", title: String(localized: "Import PDF"), symbol: "doc.richtext", run: onImportPDF),
        ]
        if DocumentScan.isAvailable {
            actions.append(HomeAction(id: "scan", title: String(localized: "Scan Documents"), symbol: "doc.viewfinder", run: onScan))
        }
        actions.append(HomeAction(id: "whiteboard", title: String(localized: "Whiteboard"), symbol: "scribble.variable", run: onWhiteboard))
        actions.append(HomeAction(id: "today", title: String(localized: "Today's Page"), symbol: "calendar", run: onToday))
        return actions
    }

    // MARK: Ask Your Notes

    /// What is left of the page under the heading and cards, and above the question field, for the chat to fill.
    private var chatHeight: CGFloat {
        max(pageHeight - topHeight - Space.x4 - Space.x8 - Space.x6 - 56 - Space.x4, 320)
    }

    private var chatSection: some View {
        VStack(alignment: .leading, spacing: Space.x3) {
            HStack(alignment: .firstTextBaseline, spacing: Space.x3) {
                Text("Ask Your Notes")
                    .displayFont(24, relativeTo: .title2)
                    .foregroundStyle(Color.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: Space.x2)
                NotesChatProviderMenu(chat: chat)
                    .buttonStyle(.manicule(.secondary, compact: true))
                    .fixedSize()
            }
            NotesChatThread(chat: chat, showsTitle: false, send: send) { passage in
                guard let record = records.first(where: { $0.id == passage.notebookID && !$0.isTrashed }) else { return }
                chat.stop()
                onOpenPage(record, passage.pageID)
            }
            .padding(Space.x5)
            .frame(maxWidth: .infinity, minHeight: chatHeight - 44, alignment: .topLeading)
            .board(in: RoundedRectangle.bar)
        }
        .accessibilityIdentifier("home.chat")
    }

    private var composer: some View {
        NotesChatComposer(chat: chat, draft: $draft, prompt: "Ask anything about your notes", send: send)
            .padding(Space.x3)
            .board(in: RoundedRectangle.bar)
            .padding(.horizontal, Space.x8)
            .padding(.vertical, Space.x3)
            .frame(maxWidth: 1080)
            .frame(maxWidth: .infinity)
            .background(alignment: .top) {
                Color.paper.overlay(alignment: .top) { Color.hairline.frame(height: 1) }
                    .ignoresSafeArea(edges: .bottom)
            }
    }

    private func send(_ text: String) {
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !chat.isAnswering else { return }
        draft = ""
        chat.ask(question)
    }
}

/// The page's heading: the word Home over today's date, how many notebooks there are, and this week's writing beside.
private struct HomeHeading: View {
    let count: Int
    let onOpenPage: (NotebookRecord, UUID) -> Void
    @Environment(WritingActivity.self) private var activity
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var width: CGFloat = 0

    var body: some View {
        let wide = width >= 600 && !dynamicTypeSize.isAccessibilitySize
        let layout = wide ? AnyLayout(HStackLayout(alignment: .bottom, spacing: Space.x8))
                          : AnyLayout(VStackLayout(alignment: .leading, spacing: Space.x5))
        layout {
            VStack(alignment: .leading, spacing: Space.x1) {
                Text("Home").metaStyle(.footnote)
                TimelineView(.periodic(from: .now, by: 900)) { context in
                    Text(context.date.formatted(.dayName))
                        .displayFont(40, relativeTo: .largeTitle)
                        .foregroundStyle(Color.ink)
                        .accessibilityAddTraits(.isHeader)
                }
                Text(String(localized: "\(count) notebooks")).metaStyle(.footnote)
            }
            .frame(maxWidth: wide ? .infinity : nil, alignment: .leading)
            if activity.isEnabled, activity.hasHistory {
                WeekStrip(week: activity.week, onOpenPage: onOpenPage)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .accessibilityIdentifier("home.heading")
    }
}

/// One way to start something from Home.
struct HomeAction: Identifiable {
    let id: String
    let title: String
    let symbol: String
    var isPrimary = false
    let run: () -> Void
}

/// The cards along the top of Home, the first in the cobalt cloth of a primary button: one row where they fit, else rows
/// as even as can be, so no card is left on its own.
struct HomeActions: View {
    let actions: [HomeAction]
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var width: CGFloat = 0

    /// How many cards to a row in `width`, each at least `minimum` wide.
    static func columns(for count: Int, width: CGFloat, minimum: CGFloat) -> Int {
        guard count > 0 else { return 1 }
        let fit = max(1, min(count, Int((width + Space.x3) / (minimum + Space.x3))))
        let rows = (count + fit - 1) / fit
        return (count + rows - 1) / rows
    }

    var body: some View {
        let minimum: CGFloat = dynamicTypeSize.isAccessibilitySize ? 220 : 128
        let columns = Self.columns(for: actions.count, width: width, minimum: minimum)
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Space.x3, alignment: .top), count: columns),
                  alignment: .leading, spacing: Space.x3) {
            ForEach(actions) { action in
                Button(action: action.run) {
                    VStack(alignment: .leading, spacing: Space.x3) {
                        Image(systemName: action.symbol)
                            .font(.title3.weight(.medium))
                            .foregroundStyle(action.isPrimary ? Color.onPrimaryCloth : Color.accentColor)
                            .frame(height: 24)
                            .accessibilityHidden(true)
                        Text(action.title)
                            .font(.subheadline.weight(.semibold))
                            .multilineTextAlignment(.leading)
                            // Every card keeps room for two lines, so a title that wraps doesn't make its card taller
                            // than the rest of the row.
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 6 : 2, reservesSpace: !dynamicTypeSize.isAccessibilitySize)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 64, alignment: .topLeading)
                    .padding(Space.x4)
                    .contentShape(RoundedRectangle.bar)
                }
                .buttonStyle(HomeCardStyle(isPrimary: action.isPrimary))
                .accessibilityIdentifier("home.action.\(action.id)")
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}

/// A Home card: a raised board, pressed into a well; the primary one is cut from the cobalt cloth.
private struct HomeCardStyle: ButtonStyle {
    let isPrimary: Bool
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle.bar
        Group {
            if isPrimary {
                configuration.label
                    .foregroundStyle(Color.onPrimaryCloth)
                    .background(Color.primaryCloth, in: shape)
                    .clothWeave(in: shape)
                    .overlay { if configuration.isPressed { shape.fill(.black.opacity(0.18)) } }
            } else {
                configuration.label
                    .foregroundStyle(Color.ink)
                    .board(in: shape, pressed: configuration.isPressed)
            }
        }
        .opacity(isEnabled ? 1 : 0.5)
        .hoverPlate(RoundedRectangle.bar)
        .animation(Motion.quick, value: configuration.isPressed)
    }
}
