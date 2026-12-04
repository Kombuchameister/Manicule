import SwiftUI
import PencilKit

/// Reads the selected handwriting as maths, shows it typeset with its TeX to correct, and offers to copy it, to type it
/// onto the page in place of the ink, or to plot the functions it holds beside the ink.
struct InkMathSheet: View {
    let ink: [PKDrawing]
    /// Asked for as a graph: once read, functions are plotted straight away and the sheet closes.
    var plotsAtOnce = false
    let replace: (String) -> Void
    let plot: ([String]) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var latex = ""
    @State private var listed: [String] = []
    @State private var model = ""
    @State private var phase = Phase.reading
    @State private var problem = ""
    @State private var copied = false
    @FocusState private var editing: Bool

    private enum Phase { case reading, ready, failed }

    /// The functions to plot: the model's, while the TeX is as it read it; after an edit, what the TeX now holds.
    @State private var readLatex = ""
    private var functions: [String] {
        latex == readLatex && !listed.isEmpty ? listed : MathExpression.functions(in: latex)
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
            .navigationTitle("Maths as TeX")
            .barGround(.surface)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { CancelToolbarItem { dismiss() } }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(Color.surface)
        .task { await read() }
    }

    private var ready: some View {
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
                    .frame(minHeight: 90)
                    .padding(Space.x2)
                    .focused($editing)
                    .well(in: RoundedRectangle.plate, focused: editing)
                    .accessibilityLabel(Text("TeX"))
                    .accessibilityIdentifier("inkmath.editor")
                if plotsAtOnce, functions.isEmpty {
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
                if !model.isEmpty {
                    Text("Read by \(model).").font(.footnote).foregroundStyle(Color.textSecondary)
                }
                (dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: Space.x3)) : AnyLayout(HStackLayout(spacing: Space.x3))) {
                    Button {
                        UIPasteboard.general.string = latex
                        copied = true
                        AccessibilityNotification.Announcement(String(localized: "Copied")).post()
                    } label: {
                        Label(copied ? "Copied" : "Copy TeX", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.manicule)
                    .accessibilityIdentifier("inkmath.copy")
                    if !functions.isEmpty {
                        Button {
                            plot(functions)
                            dismiss()
                        } label: {
                            Label("Plot", systemImage: "chart.xyaxis.line")
                        }
                        .buttonStyle(.manicule)
                        .accessibilityIdentifier("inkmath.plot")
                    }
                    Button {
                        replace(InkMath.boxText(latex))
                        dismiss()
                    } label: {
                        Label("Replace Handwriting", systemImage: "function")
                    }
                    .buttonStyle(.manicule(.primary))
                    .accessibilityIdentifier("inkmath.replace")
                }
                .disabled(latex.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(Space.x4)
        }
        .onChange(of: latex) { copied = false }
    }

    private func read() async {
        phase = .reading
        do {
            let reading = try await InkMath.read(ink)
            latex = reading.latex
            readLatex = reading.latex
            listed = reading.functions
            model = reading.model
            if plotsAtOnce, !functions.isEmpty {
                plot(functions)
                return dismiss()
            }
            phase = .ready
        } catch {
            problem = error.localizedDescription
            phase = .failed
        }
    }
}
