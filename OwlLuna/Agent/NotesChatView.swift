import SwiftUI

/// Ask Your Notes: a conversation about what is written in the notebooks, each answer with the pages it came from.
/// Tapping a source opens its page.
struct NotesChatView: View {
    @State private var chat: NotesChat
    let openPage: (UUID, UUID) -> Void
    @State private var draft = ""
    @FocusState private var typing: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(chat: NotesChat, openPage: @escaping (UUID, UUID) -> Void) {
        _chat = State(initialValue: chat)
        self.openPage = openPage
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Space.x5) {
                        if chat.turns.isEmpty { intro }
                        ForEach(chat.turns) { turn in
                            turnView(turn).id(turn.id)
                        }
                    }
                    .padding(Space.x5)
                }
                .onChange(of: chat.turns) { _, turns in
                    if let last = turns.last { withAnimation { proxy.scrollTo(last.id, anchor: .top) } }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { composer }
            .background(Color.surface)
            .navigationTitle("Ask Your Notes")
            .navigationBarTitleDisplayMode(.inline)
            .barGround(.surface)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { chat.stop(); dismiss() }.buttonStyle(.owlLuna(.secondary, inBar: true))
                }
                .boardBackground()
                ToolbarItem(placement: .primaryAction) { providerMenu }
                    .boardBackground()
            }
        }
        .presentationDetents([.large])
        .presentationBackground(Color.surface)
        .task { await chat.load() }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: Space.x3) {
            Text("Ask about \(chat.scope)")
                .displayFont(22, relativeTo: .title2)
                .foregroundStyle(Color.ink)
            Text("Questions are answered from your handwriting, typed text and recordings, as read for search. Each answer lists the pages it used; tap one to open it.")
                .font(.subheadline)
                .foregroundStyle(Color.textSecondary)
            if chat.isReading {
                HStack(spacing: Space.x2) {
                    ProgressView().controlSize(.small)
                    Text("Reading your notes…").font(.footnote).foregroundStyle(Color.textSecondary)
                }
            } else if chat.passageCount == 0 {
                Text("Nothing in these notes has been read yet. Handwriting is read in the background after it is written; try again in a little while.")
                    .font(.footnote).foregroundStyle(Color.textSecondary)
            } else {
                Text("\(chat.passageCount) pages and recordings with words in them.")
                    .font(.footnote).foregroundStyle(Color.textSecondary)
            }
            if !chat.provider.isConfigured {
                Text("\(chat.provider.title) isn't set up. Add a key or choose another model in Settings › AI Models.")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Color.ink)
            }
            ForEach(["Summarise what I wrote most recently", "What are the key formulas in my notes?", "Make me five quiz questions"], id: \.self) { example in
                Button(example) { send(example) }
                    .buttonStyle(.owlLuna(.secondary, compact: true))
                    .disabled(chat.isAnswering)
            }
        }
        .accessibilityIdentifier("notesChat.intro")
    }

    private func turnView(_ turn: NotesChat.Turn) -> some View {
        VStack(alignment: .leading, spacing: Space.x3) {
            Text(turn.question)
                .font(.body.weight(.medium))
                .foregroundStyle(Color.ink)
                .padding(.horizontal, Space.x3)
                .padding(.vertical, Space.x2)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle.plate)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityLabel(Text("You asked: \(turn.question)"))
            if let answer = turn.answer {
                TeXText(text: answer, size: 16)
                    .accessibilityLabel(Text(MathRun.spoken(answer)))
                    .accessibilityIdentifier("notesChat.answer")
                    .contextMenu {
                        Button { UIPasteboard.general.string = answer } label: { Label("Copy", systemImage: "doc.on.doc") }
                    }
                sources(turn)
                if !turn.model.isEmpty {
                    Text(turn.model).font(.caption).foregroundStyle(Color.textSecondary)
                }
            } else if let failure = turn.failure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(Color.textSecondary)
                    .accessibilityIdentifier("notesChat.failure")
            } else {
                HStack(spacing: Space.x2) {
                    ProgressView().controlSize(.small)
                    Text(turn.sources.isEmpty ? "Looking through your notes…" : "Asking \(turn.model)…")
                        .font(.subheadline).foregroundStyle(Color.textSecondary)
                }
            }
        }
    }

    @ViewBuilder
    private func sources(_ turn: NotesChat.Turn) -> some View {
        let shown = turn.shownSources
        if !shown.isEmpty {
            VStack(alignment: .leading, spacing: Space.x1) {
                Text("Sources").font(.caption.weight(.semibold)).foregroundStyle(Color.textSecondary)
                ForEach(shown, id: \.number) { source in
                    Button {
                        chat.stop()
                        dismiss()
                        openPage(source.passage.notebookID, source.passage.pageID)
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: Space.x2) {
                            Text("[\(source.number)]").font(.caption.monospacedDigit()).foregroundStyle(Color.textSecondary)
                            Text(source.passage.place).font(.subheadline).foregroundStyle(Color.accentColor)
                                .multilineTextAlignment(.leading)
                        }
                        .frame(minHeight: 32)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(Text("Opens the page"))
                }
            }
        }
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: Space.x2) {
            TextField("Ask about your notes", text: $draft, axis: .vertical)
                .lineLimit(1...5)
                .focused($typing)
                .submitLabel(.send)
                .onSubmit { send(draft) }
                .owlLunaField(focused: typing) { typing = true }
                .accessibilityIdentifier("notesChat.field")
            if chat.isAnswering {
                Button { chat.stop() } label: { Label("Stop", systemImage: "stop.fill") }
                    .buttonStyle(.owlLuna(.secondary))
                    .accessibilityIdentifier("notesChat.stop")
            } else {
                Button { send(draft) } label: { Label("Ask", systemImage: "arrow.up") }
                    .buttonStyle(.owlLuna(.primary))
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("notesChat.send")
            }
        }
        .labelStyle(dynamicTypeSize.isAccessibilitySize ? AnyLabelStyle(.titleAndIcon) : AnyLabelStyle(.iconOnly))
        .padding(Space.x3)
        .background(Color.surface)
    }

    private var providerMenu: some View {
        OwlLunaMenu {
            OwlLunaPicker(selection: Binding(get: { chat.provider }, set: { chat.provider = $0 })) {
                ForEach(chat.providers) { Text($0.title).tag($0) }
            }
            if !chat.turns.isEmpty {
                MenuBreak()
                Button { chat.clear() } label: { Label("New Chat", systemImage: "square.and.pencil") }
            }
        } label: {
            Label(chat.provider.title, systemImage: "sparkles")
        }
        .buttonStyle(.owlLuna(.secondary, inBar: true))
        .labelStyle(.titleAndIcon)
        .accessibilityIdentifier("notesChat.provider")
    }

    private func send(_ text: String) {
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !chat.isAnswering else { return }
        draft = ""
        chat.ask(question)
    }
}

/// Either of two label styles, chosen at run time.
private struct AnyLabelStyle: LabelStyle {
    private let make: (Configuration) -> AnyView

    init<Style: LabelStyle>(_ style: Style) {
        make = { AnyView(Label($0).labelStyle(style)) }
    }

    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}
