import SwiftUI

/// Which scope the Assumptions sheet was opened from.
enum AssumptionsTarget: Identifiable, Hashable {
    case notebook
    case page(UUID)

    var id: String {
        switch self {
        case .notebook: "notebook"
        case .page(let id): id.uuidString
        }
    }

    var pageID: UUID? {
        if case .page(let id) = self { return id }
        return nil
    }
}

/// Renders a short TeX string tightly sized to its natural width so it fits inside `FlowLayout` chips.
struct CompactTeXText: View {
    let text: String
    var size: CGFloat = 15
    var maxWidth: CGFloat = 240
    var tint: TextBox.Tint = .ink
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let box = TextBox(string: text, fontSize: size, tint: tint)
        let width = max(box.naturalWidth(limit: maxWidth), 12)
        let height = box.height(width: width)
        let dark = scheme == .dark
        Canvas { context, canvas in
            context.withCGContext { ctx in
                box.draw(in: ctx, rect: CGRect(origin: .zero, size: canvas), onDark: dark)
            }
        }
        .frame(width: width, height: height)
        .accessibilityLabel(Text(MathRun.spoken(text)))
    }
}

/// Interactive chip for one `MathAssumption`: tap to toggle enabled, tap `×` to remove.
private struct AssumptionChip: View {
    let assumption: MathAssumption
    let onToggle: () -> Void
    let onRemove: () -> Void
    let moveTitle: LocalizedStringKey
    let onMove: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: Space.x1) {
            Button(action: onToggle) {
                HStack(spacing: Space.x1) {
                    Image(systemName: assumption.enabled ? "checkmark.circle.fill" : "circle")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(assumption.enabled ? Color(uiColor: TextBox.Tint.moss.color(onDark: scheme == .dark)) : Color.textSecondary)
                    CompactTeXText(text: assumption.tex, size: 15, maxWidth: 220)
                        .opacity(assumption.enabled ? 1 : 0.45)
                }
                .padding(.leading, Space.x2)
                .padding(.vertical, Space.x1)
                .frame(minHeight: 34)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(MathRun.spoken(assumption.tex)))
            .accessibilityValue(Text(assumption.enabled ? "Active" : "Disabled"))
            .accessibilityHint(Text(assumption.enabled ? "Disables this assumption" : "Enables this assumption"))

            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Color.textSecondary)
                    .frame(width: 26, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Remove \(MathRun.spoken(assumption.tex))"))
        }
        .padding(.trailing, Space.x1)
        .background(assumption.enabled ? Color.surface : Color.ink.opacity(0.03), in: RoundedRectangle.plate)
        .overlay {
            if assumption.enabled {
                RoundedRectangle.plate.strokeBorder(Color.hairline, lineWidth: 1)
            } else {
                RoundedRectangle.plate.strokeBorder(Color.hairline, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
        }
        .contextMenu {
            Button(action: onToggle) {
                Label(assumption.enabled ? "Disable" : "Enable", systemImage: assumption.enabled ? "pause.circle" : "checkmark.circle")
            }
            Button(action: onMove) {
                Label(moveTitle, systemImage: "arrow.left.arrow.right")
            }
            Divider()
            Button(role: .destructive, action: onRemove) {
                Label("Remove", systemImage: "trash")
            }
        }
    }
}

/// Manages page-scoped and notebook-wide domain assumptions without typing Wolfram Language syntax.
struct AssumptionsSheet: View {
    let document: NotebookDocument
    let target: AssumptionsTarget

    @Environment(\.dismiss) private var dismiss
    @State private var scope: AssumptionScope = .page
    @State private var pageList: [MathAssumption] = []
    @State private var notebookList: [MathAssumption] = []
    @State private var draft = ""
    @State private var showCustom = false
    @State private var customLabel = ""
    @State private var customWolfram = ""
    @State private var loaded = false
    @State private var finished = false
    @State private var detent: PresentationDetent = .large
    @FocusState private var focused: Bool

    private var pageID: UUID? { target.pageID }
    private var pageNumber: Int? { pageID.flatMap { document.index(of: $0) }.map { $0 + 1 } }
    private var canAddFreeform: Bool { !MathAssumptions.parseLocal(draft).isEmpty }
    private var hasSymbols: Bool { !MathAssumptions.parseSymbols(draft).isEmpty }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.x5) {
                    if pageID != nil {
                        Picker("Scope", selection: $scope) {
                            Text("This Page").tag(AssumptionScope.page)
                            Text("This Notebook").tag(AssumptionScope.notebook)
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("assumptions.scope")
                    }

                    inputSection

                    if let pageID {
                        assumptionSection(
                            title: pageNumber.map { String(localized: "Page \($0)") } ?? String(localized: "This Page"),
                            empty: String(localized: "No page assumptions yet."),
                            items: pageList,
                            moveTitle: "Move to Notebook",
                            onToggle: { toggle($0, in: .page) },
                            onRemove: { remove($0, from: .page) },
                            onMove: { move($0, from: .page, pageID: pageID) }
                        )
                    }

                    assumptionSection(
                        title: String(localized: "Notebook (\(document.title))"),
                        empty: String(localized: "No notebook-wide assumptions yet."),
                        items: notebookList,
                        moveTitle: "Move to This Page",
                        onToggle: { toggle($0, in: .notebook) },
                        onRemove: { remove($0, from: .notebook) },
                        onMove: { if let pageID { move($0, from: .notebook, pageID: pageID) } }
                    )
                    .disabled(pageID == nil && document.isReadOnly)

                    DisclosureGroup("Custom Wolfram Predicate", isExpanded: $showCustom) {
                        VStack(alignment: .leading, spacing: Space.x3) {
                            TextField("Display TeX (e.g. |k| < \\Lambda)", text: $customLabel)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                                .padding(.vertical, Space.x2)
                                .maniculeField(focused: false)
                            TextField("Wolfram predicate (e.g. Abs[k] < \\[CapitalLambda])", text: $customWolfram)
                                .font(.body.monospaced())
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                                .padding(.vertical, Space.x2)
                                .maniculeField(focused: false)
                            Button("Add Custom Assumption") { addCustom() }
                                .buttonStyle(.manicule)
                                .disabled(customLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                          || customWolfram.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        .padding(.top, Space.x2)
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.ink)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Space.x5)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color.surface)
            .navigationTitle("Assumptions")
            .navigationBarTitleDisplayMode(.inline)
            .barGround(.surface)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        commit()
                        dismiss()
                    }
                    .buttonStyle(.manicule(.primary, inBar: true))
                    .accessibilityIdentifier("assumptions.done")
                }
                .boardBackground()
            }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            scope = pageID == nil ? .notebook : .page
            notebookList = document.manifest.assumptions
            if let pageID, let idx = document.index(of: pageID) {
                pageList = document.pages[idx].assumptions
            }
        }
        .onDisappear(perform: commit)
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationBackground(Color.surface)
    }

    private var inputSection: some View {
        VStack(alignment: .leading, spacing: Space.x3) {
            HStack(spacing: Space.x3) {
                TextField("Symbols or relation (e.g. m, ω or 0 < x < 1)", text: $draft,
                          prompt: Text("Symbols (m, omega) or 0 < x < 1").foregroundStyle(Color.textSecondary))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .focused($focused)
                    .onSubmit {
                        addFreeformDraft()
                        focused = true
                    }
                    .accessibilityLabel(Text("Symbols or assumption"))
                    .accessibilityIdentifier("assumptions.field")
                    .padding(.vertical, Space.x2)
                    .maniculeField(focused: focused) { focused = true }
                Button("Add", action: addFreeformDraft)
                    .buttonStyle(.manicule)
                    .disabled(!canAddFreeform)
                    .accessibilityIdentifier("assumptions.add")
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Space.x2) {
                    ForEach(MathAssumptions.Predicate.allCases) { predicate in
                        Button {
                            addWithPredicate(predicate)
                        } label: {
                            Text(predicate.title)
                                .font(.footnote.weight(.semibold))
                                .padding(.horizontal, Space.x3)
                                .padding(.vertical, Space.x1)
                                .frame(minHeight: 32)
                                .background(Color.ink.opacity(hasSymbols ? 0.08 : 0.04), in: Capsule())
                                .overlay(Capsule().strokeBorder(Color.hairline))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(hasSymbols ? Color.ink : Color.textSecondary)
                        .disabled(!hasSymbols)
                        .accessibilityIdentifier("assumptions.predicate.\(predicate.rawValue)")
                    }
                }
            }
            Text("Enter comma-separated symbols and tap a condition pill, or type a full inequality directly.")
                .font(.caption)
                .foregroundStyle(Color.textSecondary)
        }
    }

    private func assumptionSection(title: String, empty: String, items: [MathAssumption], moveTitle: LocalizedStringKey,
                                   onToggle: @escaping (UUID) -> Void, onRemove: @escaping (UUID) -> Void,
                                   onMove: @escaping (UUID) -> Void) -> some View {
        VStack(alignment: .leading, spacing: Space.x2) {
            Text(title).metaStyle(.footnote).accessibilityAddTraits(.isHeader)
            if items.isEmpty {
                Text(empty).font(.subheadline).foregroundStyle(Color.textSecondary).frame(minHeight: 36)
            } else {
                FlowLayout(spacing: Space.x2) {
                    ForEach(items) { item in
                        AssumptionChip(
                            assumption: item,
                            onToggle: { onToggle(item.id) },
                            onRemove: { onRemove(item.id) },
                            moveTitle: moveTitle,
                            onMove: { onMove(item.id) }
                        )
                    }
                }
            }
        }
    }

    private func append(_ added: [MathAssumption], to targetScope: AssumptionScope) {
        guard !added.isEmpty else { return }
        switch targetScope {
        case .page:
            pageList = MathAssumptions.merged(pageList + added)
        case .notebook:
            notebookList = MathAssumptions.merged(notebookList + added)
        }
    }

    private func addWithPredicate(_ predicate: MathAssumptions.Predicate) {
        let built = MathAssumptions.build(symbols: draft, predicate: predicate)
        guard !built.isEmpty else { return }
        append(built, to: pageID == nil ? .notebook : scope)
        draft = ""
    }

    private func addFreeformDraft() {
        let parsed = MathAssumptions.parseLocal(draft)
        guard !parsed.isEmpty else { return }
        append(parsed, to: pageID == nil ? .notebook : scope)
        draft = ""
    }

    private func addCustom() {
        let custom = MathAssumption(label: customLabel, wolfram: customWolfram)
        guard !custom.label.isEmpty, !custom.wolfram.isEmpty else { return }
        append([custom], to: pageID == nil ? .notebook : scope)
        customLabel = ""
        customWolfram = ""
        showCustom = false
    }

    private func toggle(_ id: UUID, in targetScope: AssumptionScope) {
        switch targetScope {
        case .page:
            if let idx = pageList.firstIndex(where: { $0.id == id }) { pageList[idx].enabled.toggle() }
        case .notebook:
            if let idx = notebookList.firstIndex(where: { $0.id == id }) { notebookList[idx].enabled.toggle() }
        }
    }

    private func remove(_ id: UUID, from targetScope: AssumptionScope) {
        switch targetScope {
        case .page:
            pageList.removeAll { $0.id == id }
        case .notebook:
            notebookList.removeAll { $0.id == id }
        }
    }

    private func move(_ id: UUID, from sourceScope: AssumptionScope, pageID: UUID) {
        switch sourceScope {
        case .page:
            guard let item = pageList.first(where: { $0.id == id }) else { return }
            pageList.removeAll { $0.id == id }
            notebookList = MathAssumptions.merged(notebookList + [item])
        case .notebook:
            guard let item = notebookList.first(where: { $0.id == id }) else { return }
            notebookList.removeAll { $0.id == id }
            pageList = MathAssumptions.merged(pageList + [item])
        }
    }

    private func commit() {
        guard !finished else { return }
        finished = true
        addFreeformDraft()
        let undo = document.undoManager
        let changesPage = pageID != nil
        if changesPage { undo.beginUndoGrouping() }
        document.setNotebookAssumptions(notebookList)
        if let pageID { document.setPageAssumptions(pageList, forPage: pageID) }
        if changesPage {
            undo.endUndoGrouping()
            undo.setActionName(String(localized: "Edit Assumptions"))
        }
    }
}
