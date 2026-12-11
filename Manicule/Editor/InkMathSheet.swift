import SwiftUI
import PencilKit

/// Reads the selected handwriting as maths, shows it typeset with its TeX to correct, and runs silent
/// Wolfram checks, computations, plots, text replacement, or assumption extraction.
struct InkMathSheet: View {
    enum Mode: Equatable {
        case convert, plot, check, compute, assumptions

        var title: LocalizedStringKey {
            switch self {
            case .convert, .plot: "Maths as TeX"
            case .check: "Check Maths"
            case .compute: "Compute Maths"
            case .assumptions: "Save as Assumptions"
            }
        }
    }

    let ink: [PKDrawing]
    var mode: Mode = .convert
    let document: NotebookDocument
    let tutor: TutorSession
    let pageID: UUID?
    let region: CGRect
    let fingerprint: String
    let replace: (String) -> Void
    let plot: ([String]) -> Void
    let placeCompute: (MathCheckService.ComputeOutput) -> Void
    let pinCheck: (DerivationCheck) -> Void
    let saveAssumptions: ([MathAssumption], AssumptionScope) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var latex = ""
    @State private var listed: [String] = []
    @State private var model = ""
    @State private var wolframModel = ""
    @State private var phase = Phase.reading
    @State private var problem = ""
    @State private var copied = false
    @State private var busyLabel: String?
    @State private var actionError: String?
    @State private var checkResult: DerivationCheck?
    @State private var computeResult: MathCheckService.ComputeOutput?
    @State private var extractedAssumptions: [MathAssumption]?
    @State private var wolframCode: WolframSource?
    @State private var editingAssumptions: AssumptionsTarget?
    @State private var detent: PresentationDetent = .large
    @FocusState private var editing: Bool

    private enum Phase { case reading, ready, failed }

    /// The functions to plot: the model's, while the TeX is as it read it; after an edit, what the TeX now holds.
    @State private var readLatex = ""
    private var functions: [String] {
        latex == readLatex && !listed.isEmpty ? listed : MathExpression.functions(in: latex)
    }

    private var activeAssumptions: [MathAssumption] {
        document.effectiveAssumptions(forPage: pageID)
    }

    var body: some View {
        NavigationStack {
            Group {
                switch phase {
                case .reading:
                    ProgressView { Text("Reading your maths…").foregroundStyle(Color.ink) }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .ready:
                    ready
                case .failed:
                    ScrollView {
                        EmptyPlate("Couldn't Read the Maths", systemImage: "function", message: Text(problem)) {
                            Button("Try Again") { Task { await read() } }
                                .buttonStyle(.manicule(.secondary))
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .accessibilityIdentifier("inkmath.failed")
                }
            }
            .background(Color.surface)
            .navigationTitle(mode.title)
            .barGround(.surface)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { CancelToolbarItem { dismiss() } }
        }
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationBackground(Color.surface)
        .task { await read() }
        .sheet(item: $wolframCode) { source in
            WolframCodeSheet(source: source, tutor: tutor)
                .presentationCornerRadius(Radius.sheet)
                .appModels()
        }
        .sheet(item: $editingAssumptions) { target in
            AssumptionsSheet(document: document, target: target)
                .presentationCornerRadius(Radius.sheet)
                .presentationBackground(Color.surface)
        }
        .interactiveDismissDisabled(busyLabel != nil)
    }

    private var ready: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: Space.x4) {
                    TeXText(text: InkMath.boxText(latex), size: 20)
                        .padding(Space.x3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .well(in: RoundedRectangle.plate)
                        .accessibilityLabel(Text(MathRun.spoken(InkMath.boxText(latex))))
                        .accessibilityIdentifier("inkmath.preview")
                    Text("TeX").font(.headline).foregroundStyle(Color.ink)
                    TextEditor(text: $latex)
                        .font(.body.monospaced())
                        .foregroundStyle(Color.ink)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 68, maxHeight: 140)
                        .padding(Space.x2)
                        .focused($editing)
                        .well(in: RoundedRectangle.plate, focused: editing)
                        .accessibilityLabel(Text("TeX"))
                        .accessibilityIdentifier("inkmath.editor")

                    assumptionsStrip

                    if mode == .plot, functions.isEmpty {
                        Text("There's no function of x here to plot. Write one like y = x^2 or f(x) = 2x + 1, or correct the TeX.")
                            .font(.footnote)
                            .foregroundStyle(Color.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("inkmath.nothingToPlot")
                    }
                    if !functions.isEmpty {
                        Text(functions.count == 1 ? "Function to plot: \(functions[0])" : "Functions to plot: \(functions.joined(separator: ", "))")
                            .font(.footnote)
                            .foregroundStyle(Color.textSecondary)
                    }
                    if !model.isEmpty || !wolframModel.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            if !model.isEmpty {
                                Text("Read by \(model).")
                            }
                            if !wolframModel.isEmpty {
                                Text("Wolfram orchestrated by \(wolframModel).")
                            }
                        }
                        .font(.footnote)
                        .foregroundStyle(Color.textSecondary)
                        .accessibilityIdentifier("inkmath.models")
                    }

                    actionButtons

                    VStack(alignment: .leading, spacing: Space.x3) {
                        if let busyLabel {
                            HStack(spacing: Space.x2) {
                                ProgressView().controlSize(.small)
                                Text(busyLabel).font(.subheadline).foregroundStyle(Color.textSecondary)
                            }
                            .padding(.vertical, Space.x2)
                        }

                        if let actionError {
                            HStack(alignment: .top, spacing: Space.x2) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(Color.tomato)
                                Text(actionError)
                                    .font(.footnote)
                                    .foregroundStyle(Color.tomato)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                            .padding(Space.x3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.tomato.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.tomato.opacity(0.3)))
                            .accessibilityIdentifier("inkmath.actionError")
                        }

                        if let checkResult {
                            checkResultView(checkResult)
                        }

                        if let computeResult {
                            computeResultView(computeResult)
                        }

                        if let extractedAssumptions {
                            extractedAssumptionsView(extractedAssumptions)
                        }
                    }
                    .id("inkmath.outcome")
                }
                .padding(Space.x4)
            }
            .onChange(of: latex) { copied = false }
            .onChange(of: busyLabel != nil) { _, active in
                if active { scrollOutcome(proxy) }
            }
            .onChange(of: actionError) { _, error in
                if error != nil { scrollOutcome(proxy) }
            }
            .onChange(of: checkResult != nil) { _, shown in
                if shown { scrollOutcome(proxy) }
            }
            .onChange(of: computeResult != nil) { _, shown in
                if shown { scrollOutcome(proxy) }
            }
            .onChange(of: extractedAssumptions != nil) { _, shown in
                if shown { scrollOutcome(proxy) }
            }
        }
    }

    private func scrollOutcome(_ proxy: ScrollViewProxy) {
        detent = .large
        withAnimation {
            proxy.scrollTo("inkmath.outcome", anchor: .bottom)
        }
    }

    private var assumptionsStrip: some View {
        VStack(alignment: .leading, spacing: Space.x1) {
            HStack {
                Text("Active Assumptions")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.textSecondary)
                Spacer()
                Button("Edit…") {
                    editingAssumptions = pageID.map(AssumptionsTarget.page) ?? .notebook
                }
                .font(.caption.weight(.semibold))
                .accessibilityIdentifier("inkmath.assumptions.edit")
            }
            if activeAssumptions.isEmpty {
                Text("None")
                    .font(.caption)
                    .foregroundStyle(Color.textSecondary)
            } else {
                FlowLayout(spacing: Space.x1) {
                    ForEach(activeAssumptions) { item in
                        CompactTeXText(text: item.tex, size: 13, maxWidth: 180)
                            .padding(.horizontal, Space.x2)
                            .padding(.vertical, 3)
                            .background(Color.ink.opacity(0.05), in: Capsule())
                            .overlay(Capsule().stroke(Color.hairline))
                    }
                }
            }
        }
    }

    private var actionButtons: some View {
        let disabled = latex.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busyLabel != nil
        return FlowLayout(spacing: Space.x2) {
            if WolframHost.isSetUp {
                Button {
                    runCheck()
                } label: {
                    Label("Check", systemImage: "checkmark.seal")
                }
                .buttonStyle(.manicule(mode == .check ? .primary : .secondary))
                .disabled(disabled)
                .accessibilityIdentifier("inkmath.check")

                Button {
                    runCompute()
                } label: {
                    Label("Compute", systemImage: "sum")
                }
                .buttonStyle(.manicule(mode == .compute ? .primary : .secondary))
                .disabled(disabled)
                .accessibilityIdentifier("inkmath.compute")
            }

            Button {
                runExtractAssumptions()
            } label: {
                Label("As Assumptions", systemImage: "slider.horizontal.3")
            }
            .buttonStyle(.manicule(mode == .assumptions ? .primary : .secondary))
            .disabled(disabled)
            .accessibilityIdentifier("inkmath.assumptions")

            Button {
                UIPasteboard.general.string = latex
                copied = true
                AccessibilityNotification.Announcement(String(localized: "Copied")).post()
            } label: {
                Label(copied ? "Copied" : "Copy TeX", systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.manicule)
            .disabled(latex.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityIdentifier("inkmath.copy")

            if !functions.isEmpty {
                Button {
                    plot(functions)
                    dismiss()
                } label: {
                    Label("Plot", systemImage: "chart.xyaxis.line")
                }
                .buttonStyle(.manicule)
                .disabled(busyLabel != nil)
                .accessibilityIdentifier("inkmath.plot")
            }

            Button {
                replace(InkMath.boxText(latex))
                dismiss()
            } label: {
                Label("Replace Handwriting", systemImage: "function")
            }
            .buttonStyle(.manicule(mode == .convert ? .primary : .secondary))
            .disabled(disabled)
            .accessibilityIdentifier("inkmath.replace")
        }
    }

    private func checkResultView(_ check: DerivationCheck) -> some View {
        let tone = verdictColor(check.overall)
        return VStack(alignment: .leading, spacing: Space.x3) {
            HStack(spacing: Space.x2) {
                Image(systemName: check.overall.systemImage)
                    .foregroundStyle(tone)
                Text(check.overall.label)
                    .font(.headline)
                    .foregroundStyle(Color.ink)
                Spacer()
                Button {
                    pinCheck(check)
                    dismiss()
                } label: {
                    Label("Pin Check on Page", systemImage: "pin")
                }
                .buttonStyle(.manicule(.primary, compact: true))
                .disabled(document.isReadOnly)
                .accessibilityIdentifier("inkmath.pinCheck")
            }

            ForEach(check.steps) { step in
                let stepTone = verdictColor(step.verdict)
                VStack(alignment: .leading, spacing: Space.x1) {
                    HStack(spacing: Space.x2) {
                        Image(systemName: step.verdict.systemImage).foregroundStyle(stepTone)
                        Text("Step \(step.index) · \(step.operation)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.ink)
                        Spacer()
                        Text(step.verdict.label)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(stepTone)
                        if let code = step.wolframCode {
                            Button {
                                wolframCode = WolframSource(code: code, lhs: nil, pageID: pageID)
                            } label: {
                                WolframFlag()
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    let from = step.fromTeX.trimmingCharacters(in: .whitespacesAndNewlines)
                    let to = step.toTeX.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !from.isEmpty || !to.isEmpty {
                        let tex = (from.isEmpty || to.isEmpty || from == to) ? "$$\(from.isEmpty ? to : from)$$" : "$$\(from) \\;\\longrightarrow\\; \(to)$$"
                        TeXText(text: tex, size: 16)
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
            if let orchestrationModel = check.wolframModel, !orchestrationModel.isEmpty {
                Text("Wolfram orchestrated by \(orchestrationModel).")
                    .font(.caption)
                    .foregroundStyle(Color.textSecondary)
            }
        }
        .padding(Space.x3)
        .background(tone.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(tone.opacity(0.3)))
    }

    private func computeResultView(_ output: MathCheckService.ComputeOutput) -> some View {
        VStack(alignment: .leading, spacing: Space.x3) {
            HStack {
                Text("Wolfram Result").font(.headline).foregroundStyle(Color.ink)
                Spacer()
                Button {
                    wolframCode = WolframSource(code: output.plan.code, lhs: output.plan.lhs, isPlot: output.result.isPlot,
                                                pageID: pageID, suggestedAssumptions: output.newAssumptions)
                } label: {
                    WolframFlag()
                }
                .buttonStyle(.plain)
                Button {
                    placeCompute(output)
                    dismiss()
                } label: {
                    Label("Place on Page", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.manicule(.primary, compact: true))
                .disabled(document.isReadOnly)
                .accessibilityIdentifier("inkmath.placeCompute")
            }

            if !output.result.tex.isEmpty {
                TeXText(text: "$$\(TutorSession.wolframEquation(lhs: output.plan.lhs, result: output.result.tex))$$", size: 18)
                    .padding(Space.x3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.ink.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else if output.result.isPlot {
                Text("Plot ready to place on the page.")
                    .font(.subheadline)
                    .foregroundStyle(Color.textSecondary)
            }

            let activeKeys = Set(activeAssumptions.map { MathAssumptions.normalizedKey($0.wolfram) })
            let pendingAssumptions = output.newAssumptions.filter { !activeKeys.contains(MathAssumptions.normalizedKey($0.wolfram)) }
            if !pendingAssumptions.isEmpty {
                VStack(alignment: .leading, spacing: Space.x1) {
                    Text("Remember for page").font(.caption.weight(.medium)).foregroundStyle(Color.textSecondary)
                    FlowLayout(spacing: Space.x1) {
                        ForEach(pendingAssumptions) { item in
                            Button {
                                document.addAssumptions([item], scope: .page, pageID: pageID)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "plus").font(.caption2.weight(.bold))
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
            if !output.model.isEmpty {
                Text("Wolfram orchestrated by \(output.model).")
                    .font(.caption)
                    .foregroundStyle(Color.textSecondary)
            }
        }
        .padding(Space.x3)
        .background(Color.ink.opacity(0.03), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.hairline))
    }

    private func extractedAssumptionsView(_ list: [MathAssumption]) -> some View {
        VStack(alignment: .leading, spacing: Space.x3) {
            Text("Extracted Assumptions").font(.headline).foregroundStyle(Color.ink)
            if list.isEmpty {
                Text("No domain assumptions recognized in this selection.")
                    .font(.footnote)
                    .foregroundStyle(Color.textSecondary)
            } else {
                FlowLayout(spacing: Space.x1) {
                    ForEach(list) { item in
                        CompactTeXText(text: item.tex, size: 15, maxWidth: 200)
                            .padding(.horizontal, Space.x2)
                            .padding(.vertical, 4)
                            .background(Color.surface, in: RoundedRectangle.plate)
                            .overlay(RoundedRectangle.plate.stroke(Color.hairline))
                    }
                }
                HStack(spacing: Space.x2) {
                    if pageID != nil {
                        Button("Save to Page") {
                            saveAssumptions(list, .page)
                            dismiss()
                        }
                        .buttonStyle(.manicule(.primary, compact: true))
                    }
                    Button("Save to Notebook") {
                        saveAssumptions(list, .notebook)
                        dismiss()
                    }
                    .buttonStyle(.manicule(pageID == nil ? .primary : .secondary, compact: true))
                }
            }
        }
        .padding(Space.x3)
        .background(Color.ink.opacity(0.03), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.hairline))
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

    private func read() async {
        phase = .reading
        do {
            let reading = try await InkMath.read(ink)
            latex = reading.latex
            readLatex = reading.latex
            listed = reading.functions
            model = reading.model
            if mode == .plot, !functions.isEmpty {
                plot(functions)
                return dismiss()
            }
            phase = .ready
            switch mode {
            case .check:
                if WolframHost.isSetUp { runCheck() }
            case .compute:
                if WolframHost.isSetUp { runCompute() }
            case .assumptions:
                runExtractAssumptions()
            case .convert, .plot:
                break
            }
        } catch {
            problem = error.localizedDescription
            detent = .large
            phase = .failed
        }
    }

    private func runCheck() {
        detent = .large
        busyLabel = String(localized: "Checking with Wolfram…")
        actionError = nil
        checkResult = nil
        computeResult = nil
        extractedAssumptions = nil
        wolframModel = ""
        let tex = latex, drawings = ink, assum = activeAssumptions, reg = region, fp = fingerprint
        Task {
            defer { busyLabel = nil }
            do {
                let pictures = await Task.detached(priority: .userInitiated) { InkMath.pictures(of: drawings) }.value
                let result = try await MathCheckService.checkDerivation(
                    latex: tex, ink: pictures, assumptions: assum, region: reg, fingerprint: fp
                )
                checkResult = result
                wolframModel = result.wolframModel ?? ""
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func runCompute() {
        detent = .large
        busyLabel = String(localized: "Computing with Wolfram…")
        actionError = nil
        checkResult = nil
        computeResult = nil
        extractedAssumptions = nil
        wolframModel = ""
        let tex = latex, drawings = ink, assum = activeAssumptions
        Task {
            defer { busyLabel = nil }
            do {
                let pictures = await Task.detached(priority: .userInitiated) { InkMath.pictures(of: drawings) }.value
                let result = try await MathCheckService.compute(latex: tex, ink: pictures, assumptions: assum)
                computeResult = result
                wolframModel = result.model
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func runExtractAssumptions() {
        detent = .large
        busyLabel = String(localized: "Reading assumptions…")
        actionError = nil
        checkResult = nil
        computeResult = nil
        extractedAssumptions = nil
        wolframModel = ""
        let tex = latex, drawings = ink
        Task {
            defer { busyLabel = nil }
            do {
                let pictures = await Task.detached(priority: .userInitiated) { InkMath.pictures(of: drawings) }.value
                let output = try await MathCheckService.extractAssumptions(latex: tex, ink: pictures)
                extractedAssumptions = output.assumptions
                wolframModel = output.model ?? ""
            } catch {
                actionError = error.localizedDescription
            }
        }
    }
}
