import SwiftUI

/// Ask Your Notes in a sheet: a conversation about what is written in the notebooks, each answer with the model that
/// gave it and the pages it came from. Tapping a source opens its page.
struct NotesChatView: View {
    @State private var chat: NotesChat
    let openPage: (UUID, UUID) -> Void
    @State private var draft = ""
    @Environment(\.dismiss) private var dismiss

    init(chat: NotesChat, openPage: @escaping (UUID, UUID) -> Void) {
        _chat = State(initialValue: chat)
        self.openPage = openPage
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    NotesChatThread(chat: chat, showsTitle: true, send: send) { passage in
                        chat.stop()
                        dismiss()
                        openPage(passage.notebookID, passage.pageID)
                    }
                    .padding(Space.x5)
                    .frame(maxWidth: 820)
                    .frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: chat.turns.count) { _, _ in
                    if let last = chat.turns.last { withAnimation { proxy.scrollTo(last.id, anchor: .top) } }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                NotesChatComposer(chat: chat, draft: $draft, send: send)
                    .frame(maxWidth: 820)
                    .padding(Space.x3)
                    .frame(maxWidth: .infinity)
                    .background(Color.surface)
            }
            .background(Color.surface)
            .navigationTitle("Ask Your Notes")
            .navigationBarTitleDisplayMode(.inline)
            .barGround(.surface)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { chat.stop(); dismiss() }.buttonStyle(.manicule(.secondary, inBar: true))
                }
                .boardBackground()
                ToolbarItem(placement: .primaryAction) {
                    NotesChatProviderMenu(chat: chat).buttonStyle(.manicule(.secondary, inBar: true))
                }
                .boardBackground()
            }
        }
        .presentationDetents([.large])
        .presentationBackground(Color.surface)
        .task { await chat.load() }
    }

    private func send(_ text: String) {
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !chat.isAnswering else { return }
        draft = ""
        chat.ask(question)
    }
}

/// The conversation: an introduction until the first question, then each question with its answer, the model that
/// gave it, and the pages it used.
struct NotesChatThread: View {
    let chat: NotesChat
    /// Whether the introduction names what is asked about; Home has a heading of its own.
    var showsTitle = true
    let send: (String) -> Void
    let openSource: (NotePassage) -> Void

    var body: some View {
        LazyVStack(alignment: .leading, spacing: Space.x6) {
            if chat.turns.isEmpty { intro }
            ForEach(chat.turns) { turn in
                turnView(turn).id(turn.id)
            }
        }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: Space.x3) {
            if showsTitle {
                Text("Ask about \(chat.scope)")
                    .displayFont(22, relativeTo: .title2)
                    .foregroundStyle(Color.ink)
            }
            Text("Questions are answered from your handwriting, typed text, imported PDFs, scans and recordings. Each answer names the model that wrote it and lists the pages it used; tap one to open it.")
                .font(.subheadline)
                .foregroundStyle(Color.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            status
            if !chat.provider.isConfigured {
                Text("\(chat.provider.title) isn't set up. Add a key or choose another model in Settings › AI Models.")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Color.ink)
            }
            FlowLayout(spacing: Space.x2) {
                ForEach(["Summarise what I wrote most recently", "What are the key formulas in my notes?", "Make me five quiz questions"], id: \.self) { example in
                    Button(example) { send(example) }
                        .buttonStyle(.manicule(.secondary, compact: true))
                        .disabled(chat.isAnswering)
                }
            }
        }
        .accessibilityIdentifier("notesChat.intro")
    }

    @ViewBuilder
    private var status: some View {
        if let reading = chat.reading {
            HStack(spacing: Space.x2) {
                ProgressView(value: Double(reading.done), total: Double(max(reading.total, 1)))
                    .frame(maxWidth: 160)
                Text("Reading \(reading.done) of \(reading.total) pages not yet read for search…")
                    .font(.footnote).foregroundStyle(Color.textSecondary)
            }
            .accessibilityElement(children: .combine)
        } else if chat.isReading {
            HStack(spacing: Space.x2) {
                ProgressView().controlSize(.small)
                Text("Reading your notes…").font(.footnote).foregroundStyle(Color.textSecondary)
            }
        } else if chat.stillReading > 0 {
            Text("\(chat.passageCount) pages and recordings with words in them so far; \(chat.stillReading) more pages are being read.")
                .font(.footnote).foregroundStyle(Color.textSecondary)
        } else if chat.passageCount == 0 {
            Text("Nothing in these notes has words to read yet.")
                .font(.footnote).foregroundStyle(Color.textSecondary)
        } else {
            Text("\(chat.passageCount) pages and recordings with words in them.")
                .font(.footnote).foregroundStyle(Color.textSecondary)
        }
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
                ModelLine(model: turn.model, reasoning: turn.reasoning)
                TeXText(text: answer, size: 16)
                    .accessibilityLabel(Text(MathRun.spoken(answer)))
                    .accessibilityIdentifier("notesChat.answer")
                    .contextMenu {
                        Button { UIPasteboard.general.string = answer } label: { Label("Copy", systemImage: "doc.on.doc") }
                    }
                sources(turn)
                if turn.unread > 0 {
                    Text("\(turn.unread) pages weren't read yet for this answer. They're being read now; ask again in a little while to include them.")
                        .font(.footnote).foregroundStyle(Color.textSecondary)
                }
            } else if let failure = turn.failure {
                ModelLine(model: turn.model, reasoning: turn.reasoning)
                Label(failure, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(Color.textSecondary)
                    .accessibilityIdentifier("notesChat.failure")
            } else {
                HStack(spacing: Space.x2) {
                    ProgressView().controlSize(.small)
                    Group {
                        if let reading = chat.reading {
                            Text("Reading \(reading.done) of \(reading.total) pages…")
                        } else if turn.sources.isEmpty {
                            Text("Looking through your notes…")
                        } else {
                            Text("Asking \(turn.model)…")
                        }
                    }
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
                        openSource(source.passage)
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: Space.x2) {
                            Text("[\(source.number)]").font(.caption.monospacedDigit()).foregroundStyle(Color.textSecondary)
                            Text(source.passage.place).font(.subheadline).foregroundStyle(Color.accentColor)
                                .multilineTextAlignment(.leading)
                            if source.passage.kind == .pdf {
                                Text("PDF").font(.caption2.weight(.bold)).foregroundStyle(Color.textSecondary)
                            }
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
}

/// Which model wrote an answer, such as "ChatGPT Plan · gpt-6-luna", and how hard it was asked to reason.
struct ModelLine: View {
    let model: String
    let reasoning: String?

    var body: some View {
        if !model.isEmpty {
            HStack(spacing: Space.x2) {
                Label(model, systemImage: "sparkles")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let reasoning {
                    Text(reasoning)
                        .font(.caption2.weight(.semibold).smallCaps())
                        .tracking(0.4)
                        .foregroundStyle(Color.textSecondary)
                        .padding(.horizontal, Space.x2)
                        .padding(.vertical, 2)
                        .plate(in: RoundedRectangle.plate, flat: true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text(reasoning.map { "Answered by \(model), \($0)" } ?? "Answered by \(model)"))
            .accessibilityIdentifier("notesChat.model")
        }
    }
}

/// The field a question is typed in, and the button that asks it or stops the answer.
struct NotesChatComposer: View {
    let chat: NotesChat
    @Binding var draft: String
    var prompt: LocalizedStringKey = "Ask about your notes"
    let send: (String) -> Void
    @FocusState private var typing: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(alignment: .bottom, spacing: Space.x2) {
            TextField(prompt, text: $draft, axis: .vertical)
                .lineLimit(1...5)
                .focused($typing)
                .submitLabel(.send)
                .onSubmit { send(draft) }
                .maniculeField(focused: typing) { typing = true }
                .accessibilityIdentifier("notesChat.field")
            if chat.isAnswering {
                Button { chat.stop() } label: { Label("Stop", systemImage: "stop.fill") }
                    .buttonStyle(.manicule(.secondary))
                    .accessibilityIdentifier("notesChat.stop")
            } else {
                Button { send(draft) } label: { Label("Ask", systemImage: "arrow.up") }
                    .buttonStyle(.manicule(.primary))
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("notesChat.send")
            }
        }
        .labelStyle(dynamicTypeSize.isAccessibilitySize ? AnyLabelStyle(.titleAndIcon) : AnyLabelStyle(.iconOnly))
    }
}

/// Who answers, from the providers that are set up, and a new chat.
struct NotesChatProviderMenu: View {
    let chat: NotesChat

    var body: some View {
        ManiculeMenu {
            ManiculePicker(selection: Binding(get: { chat.provider }, set: { chat.provider = $0 })) {
                ForEach(chat.providers) { provider in
                    Text(AIClient.label(provider, model: AISettings.model(for: .notes, provider: provider))).tag(provider)
                }
            }
            if !chat.turns.isEmpty {
                MenuBreak()
                Button { chat.clear() } label: { Label("New Chat", systemImage: "square.and.pencil") }
            }
        } label: {
            Label(chat.provider.title, systemImage: "sparkles")
        }
        .labelStyle(.titleAndIcon)
        .accessibilityIdentifier("notesChat.provider")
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
