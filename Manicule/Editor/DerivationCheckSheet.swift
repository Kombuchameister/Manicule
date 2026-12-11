import SwiftUI
import PencilKit

/// Inspects a pinned `DerivationCheck` badge, shows step-by-step Wolfram results, flags stale ink edits,
/// and supports one-tap re-checking.
struct DerivationCheckSheet: View {
    let selection: ItemSelection
    let session: EditorSession

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var currentInk: PKDrawing?
    @State private var rechecking = false
    @State private var errorMessage: String?
    @State private var copied = false
    @State private var wolframCode: WolframSource?
    @State private var editingAssumptions: AssumptionsTarget?
    @State private var detent: PresentationDetent = .large

    private var document: NotebookDocument { session.document }

    private var check: DerivationCheck? {
        document.pages.first { $0.id == selection.pageID }?
            .items.first { $0.id == selection.itemID }?.check
    }

    private var isStale: Bool {
        guard let check, let currentInk else { return false }
        return check.isStale(for: currentInk)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let check {
                    ScrollView {
                        VStack(alignment: .leading, spacing: Space.x4) {
                            verdictBanner(check)

                            if isStale {
                                staleBanner
                            }

                            if let errorMessage {
                                Text(errorMessage)
                                    .font(.footnote)
                                    .foregroundStyle(Color.tomato)
                                    .textSelection(.enabled)
                            }

                            stepsSection(check)

                            assumptionsSection(check)

                            actionsRow(check)
                        }
                        .padding(Space.x4)
                    }
                } else {
                    EmptyPlate("Check Removed", systemImage: "checkmark.seal",
                               message: Text("This check badge is no longer on the page.")) {
                        Button("Close") { dismiss() }.buttonStyle(.manicule(.secondary))
                    }
                }
            }
            .background(Color.surface)
            .navigationTitle("Maths Check")
            .navigationBarTitleDisplayMode(.inline)
            .barGround(.surface)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .buttonStyle(.manicule(.primary, inBar: true))
                }
                .boardBackground()
            }
        }
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationBackground(Color.surface)
        .task {
            currentInk = await document.ink(selection.pageID)
        }
        .sheet(item: $wolframCode) { source in
            WolframCodeSheet(source: source, tutor: session.tutor)
                .presentationCornerRadius(Radius.sheet)
                .appModels()
        }
        .sheet(item: $editingAssumptions) { target in
            AssumptionsSheet(document: document, target: target)
                .presentationCornerRadius(Radius.sheet)
                .presentationBackground(Color.surface)
        }
        .interactiveDismissDisabled(rechecking)
    }

    private func verdictBanner(_ check: DerivationCheck) -> some View {
        let tone = verdictColor(check.overall)
        return HStack(spacing: Space.x3) {
            Image(systemName: check.overall.systemImage)
                .font(.title3.weight(.semibold))
                .foregroundStyle(tone)
            VStack(alignment: .leading, spacing: 2) {
                Text(check.overall.label)
                    .font(.headline)
                    .foregroundStyle(Color.ink)
                Text("Checked \(check.checkedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(Color.textSecondary)
                if let wolframModel = check.wolframModel, !wolframModel.isEmpty {
                    Text("Wolfram orchestrated by \(wolframModel)")
                        .font(.caption)
                        .foregroundStyle(Color.textSecondary)
                }
            }
            Spacer()
            Button {
                recheck(check)
            } label: {
                if rechecking {
                    ProgressView().controlSize(.small)
                } else {
                    Label("Re-check", systemImage: "arrow.clockwise")
                }
            }
            .buttonStyle(.manicule(.secondary, compact: true))
            .disabled(rechecking || document.isReadOnly || !WolframHost.isSetUp)
            .accessibilityIdentifier("check.recheck")
        }
        .padding(Space.x3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tone.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(tone.opacity(0.35)))
    }

    private var staleBanner: some View {
        HStack(spacing: Space.x3) {
            Image(systemName: "pencil.and.outline")
                .foregroundStyle(Color.ink)
            Text("The handwriting inside this checked area changed since the last check.")
                .font(.footnote)
                .foregroundStyle(Color.ink)
            Spacer(minLength: Space.x2)
            if let check {
                Button("Re-check Now") { recheck(check) }
                    .buttonStyle(.manicule(.primary, compact: true))
                    .disabled(rechecking || document.isReadOnly || !WolframHost.isSetUp)
            }
        }
        .padding(Space.x3)
        .background(Color.mustard.opacity(0.24), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.mustard))
    }

    private func stepsSection(_ check: DerivationCheck) -> some View {
        VStack(alignment: .leading, spacing: Space.x3) {
            Text("Steps").font(.headline).foregroundStyle(Color.ink)
            ForEach(check.steps) { step in
                let tone = verdictColor(step.verdict)
                VStack(alignment: .leading, spacing: Space.x2) {
                    HStack(spacing: Space.x2) {
                        Image(systemName: step.verdict.systemImage)
                            .foregroundStyle(tone)
                        Text("Step \(step.index) · \(step.operation)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.ink)
                        Spacer()
                        Text(step.verdict.label)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(tone)
                        if let code = step.wolframCode {
                            Button {
                                wolframCode = WolframSource(code: code, lhs: nil, pageID: selection.pageID)
                            } label: {
                                WolframFlag()
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text("Show Wolfram Code for Step \(step.index)"))
                        }
                    }

                    let equationTeX = stepDisplayTeX(step)
                    if !equationTeX.isEmpty {
                        TeXText(text: equationTeX, size: 17)
                    }

                    if !step.note.isEmpty {
                        Text(step.note)
                            .font(.footnote)
                            .foregroundStyle(step.verdict == .inconsistent ? Color.tomato : Color.textSecondary)
                            .textSelection(.enabled)
                    }
                }
                .padding(Space.x3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.ink.opacity(0.03), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.hairline))
            }
        }
    }

    private func assumptionsSection(_ check: DerivationCheck) -> some View {
        let activeKeys = Set(document.effectiveAssumptions(forPage: selection.pageID).map { MathAssumptions.normalizedKey($0.wolfram) })
        let unsaved = check.assumptions.filter { !activeKeys.contains(MathAssumptions.normalizedKey($0.wolfram)) }
        return VStack(alignment: .leading, spacing: Space.x2) {
            HStack {
                Text("Assumptions Used").font(.subheadline.weight(.semibold)).foregroundStyle(Color.ink)
                Spacer()
                Button("Edit…") { editingAssumptions = .page(selection.pageID) }
                    .font(.caption.weight(.semibold))
            }
            if check.assumptions.isEmpty {
                Text("None.").font(.footnote).foregroundStyle(Color.textSecondary)
            } else {
                FlowLayout(spacing: Space.x1) {
                    ForEach(check.assumptions) { item in
                        CompactTeXText(text: item.tex, size: 14, maxWidth: 200)
                            .padding(.horizontal, Space.x2)
                            .padding(.vertical, 4)
                            .background(Color.ink.opacity(0.05), in: Capsule())
                            .overlay(Capsule().stroke(Color.hairline))
                    }
                }
            }
            if !unsaved.isEmpty {
                FlowLayout(spacing: Space.x1) {
                    ForEach(unsaved) { item in
                        Button {
                            document.addAssumptions([item], scope: .page, pageID: selection.pageID)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "plus").font(.caption2.weight(.bold))
                                Text("Remember").font(.caption2.weight(.medium))
                                CompactTeXText(text: item.tex, size: 13, maxWidth: 180)
                            }
                            .padding(.horizontal, Space.x2)
                            .padding(.vertical, 3)
                            .background(Color.mustard.opacity(0.22), in: Capsule())
                            .overlay(Capsule().stroke(Color.mustard))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func actionsRow(_ check: DerivationCheck) -> some View {
        HStack(spacing: Space.x3) {
            if !check.equations.isEmpty {
                Button {
                    UIPasteboard.general.string = check.equations.joined(separator: "\n")
                    copied = true
                } label: {
                    Label(copied ? "Copied" : "Copy TeX", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.manicule)
            }
            Spacer()
            if !document.isReadOnly {
                Button(role: .destructive) {
                    document.updateItems(onPage: selection.pageID, actionName: String(localized: "Delete Maths Check")) { items in
                        items.removeAll { $0.id == selection.itemID }
                    }
                    dismiss()
                } label: {
                    Label("Remove Badge", systemImage: "trash")
                }
                .buttonStyle(.manicule(.destructive))
            }
        }
    }

    private func stepDisplayTeX(_ step: DerivationCheck.Step) -> String {
        let from = step.fromTeX.trimmingCharacters(in: .whitespacesAndNewlines)
        let to = step.toTeX.trimmingCharacters(in: .whitespacesAndNewlines)
        if from.isEmpty && to.isEmpty { return "" }
        if from.isEmpty { return "$$\(to)$$" }
        if to.isEmpty || from == to { return "$$\(from)$$" }
        return "$$\(from) \\;\\longrightarrow\\; \(to)$$"
    }

    private func verdictColor(_ verdict: DerivationCheck.Verdict) -> Color {
        let dark = scheme == .dark
        return switch verdict {
        case .verified: Color(uiColor: TextBox.Tint.moss.color(onDark: dark))
        case .numericallyConsistent: Color(uiColor: TextBox.Tint.cobalt.color(onDark: dark))
        case .warning: Color.mustard
        case .inconsistent: Color.tomato
        case .inconclusive: Color.textSecondary
        }
    }

    private func recheck(_ current: DerivationCheck) {
        rechecking = true
        errorMessage = nil
        Task {
            defer { rechecking = false }
            do {
                let drawing = await document.ink(selection.pageID)
                currentInk = drawing
                let regionDrawing = DerivationCheck.strokes(of: drawing, in: current.inkRegion)
                guard !regionDrawing.strokes.isEmpty else {
                    errorMessage = String(localized: "No ink remains in this checked region.")
                    return
                }
                let reading = try await InkMath.read([regionDrawing])
                let shots = InkMath.pictures(of: [regionDrawing])
                let fingerprint = DerivationCheck.fingerprint(of: drawing, in: current.inkRegion)
                let assumptions = document.effectiveAssumptions(forPage: selection.pageID)
                let updated = try await MathCheckService.checkDerivation(
                    latex: reading.latex,
                    ink: shots,
                    assumptions: assumptions,
                    region: current.inkRegion,
                    fingerprint: fingerprint
                )
                document.updateItems(onPage: selection.pageID, actionName: String(localized: "Re-check Maths")) { items in
                    guard let index = items.firstIndex(where: { $0.id == selection.itemID }) else { return }
                    items[index].content = .check(updated)
                    items[index].size = CheckBadgeArt.size(for: updated)
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
