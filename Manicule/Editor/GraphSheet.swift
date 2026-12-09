import SwiftUI

/// Makes or edits a graph: the functions, each in its colour, the range of x, and y fitted or set, with the graph drawn
/// as it will look on the page.
struct GraphSheet: View {
    let title: LocalizedStringKey
    let done: (FunctionGraph) -> Void
    @State private var graph: FunctionGraph
    @State private var xMin: String
    @State private var xMax: String
    @State private var yMin: String
    @State private var yMax: String
    @State private var fitsY: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @FocusState private var focused: UUID?

    init(_ graph: FunctionGraph, title: LocalizedStringKey = "Graph", done: @escaping (FunctionGraph) -> Void) {
        self.title = title
        self.done = done
        var start = graph
        if start.curves.isEmpty { start.curves = [FunctionGraph.Curve(expression: "", tint: start.nextTint)] }
        _graph = State(initialValue: start)
        _xMin = State(initialValue: Self.text(graph.xMin))
        _xMax = State(initialValue: Self.text(graph.xMax))
        _yMin = State(initialValue: graph.yMin.map(Self.text) ?? "")
        _yMax = State(initialValue: graph.yMax.map(Self.text) ?? "")
        _fitsY = State(initialValue: graph.fixedYRange == nil)
    }

    /// A graph Wolfram computed: its curves, their names and its ranges come from its code, so only colours and the grid
    /// change here. Editing a name or a range would change the key or the axes without changing what is drawn.
    private var fromWolfram: Bool { graph.wolframCode != nil }

    private static func text(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(value)
    }

    private static func number(_ text: String) -> Double? {
        let trimmed = MathExpression.normalized(text).trimmingCharacters(in: .whitespaces)
        if let value = Double(trimmed) { return value }
        // "2pi", "-pi/2": anything that reads as a constant.
        guard let expression = try? MathExpression(trimmed) else { return nil }
        let value = expression(0)
        return value.isFinite && expression(1) == value ? value : nil
    }

    /// The graph as the fields now set it.
    private var shown: FunctionGraph {
        var shown = graph
        shown.curves = graph.curves.filter { $0.samples != nil || !$0.expression.trimmingCharacters(in: .whitespaces).isEmpty }
        shown.xMin = Self.number(xMin) ?? graph.xMin
        shown.xMax = Self.number(xMax) ?? graph.xMax
        shown.yMin = fitsY ? nil : Self.number(yMin)
        shown.yMax = fitsY ? nil : Self.number(yMax)
        return shown
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.x5) {
                    Canvas { context, size in
                        context.withCGContext { ctx in
                            GraphArt.draw(shown, in: ctx, rect: CGRect(origin: .zero, size: size), onDark: scheme == .dark)
                        }
                    }
                    .aspectRatio(4 / 3, contentMode: .fit)
                    .frame(maxWidth: 520)
                    .frame(maxWidth: .infinity)
                    .accessibilityElement()
                    .accessibilityLabel(Text(shown.spoken))
                    .accessibilityIdentifier("graph.preview")

                    VStack(alignment: .leading, spacing: Space.x3) {
                        Text(fromWolfram ? "Curves" : "Functions of x").font(.headline).foregroundStyle(Color.ink)
                        ForEach($graph.curves) { $curve in curveRow($curve) }
                        if fromWolfram {
                            Text("The curves Wolfram computed, their names and the ranges come from its code. To change them, open Wolfram Code beside the graph, edit the code and run it again. Functions you add here are yours to change.")
                                .font(.footnote)
                                .foregroundStyle(Color.textSecondary)
                                .accessibilityIdentifier("graph.wolframNote")
                        }
                        Button {
                            let curve = FunctionGraph.Curve(expression: "", tint: graph.nextTint)
                            graph.curves.append(curve)
                            focused = curve.id
                        } label: {
                            Label("Add Function", systemImage: "plus")
                        }
                        .buttonStyle(.manicule(.secondary, compact: true))
                        .disabled(graph.curves.filter { $0.samples == nil }.count >= 6)
                        .accessibilityIdentifier("graph.add")
                        Text("Write them as you would on paper: x^2 - 4, 2sin(3x), sqrt(x), |x|, e^(-x), ln x, f(x) = 1/x.")
                            .font(.footnote)
                            .foregroundStyle(Color.textSecondary)
                    }

                    VStack(alignment: .leading, spacing: Space.x3) {
                        Text("Range").font(.headline).foregroundStyle(Color.ink)
                        if fromWolfram {
                            fixedRange("x", graph.xRange)
                            fixedRange("y", graph.yRange)
                        } else {
                            rangeRow("x from", $xMin, "to", $xMax, identifier: "graph.x")
                            Toggle("Fit y to the Curves", isOn: $fitsY)
                                .accessibilityIdentifier("graph.fit")
                            if !fitsY {
                                rangeRow("y from", $yMin, "to", $yMax, identifier: "graph.y")
                            }
                        }
                        Toggle("Grid", isOn: $graph.showsGrid)
                    }
                }
                .padding(Space.x5)
            }
            .background(Color.surface)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .barGround(.surface)
            .toolbar {
                CancelToolbarItem { dismiss() }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        done(shown)
                        dismiss()
                    }
                    .buttonStyle(.manicule(.primary, inBar: true))
                    .disabled(!shown.isDrawable)
                    .accessibilityIdentifier("graph.done")
                }
                .boardBackground()
            }
        }
        .presentationDetents([.large])
        .presentationBackground(Color.surface)
    }

    private func curveRow(_ curve: Binding<FunctionGraph.Curve>) -> some View {
        let text = curve.wrappedValue.expression.trimmingCharacters(in: .whitespaces)
        // A curve Wolfram computed is drawn from its points: its text is only its name in the key.
        let fromWolfram = curve.wrappedValue.samples != nil
        let problem: String? = text.isEmpty || fromWolfram ? nil : {
            do { _ = try MathExpression(text); return nil } catch let error as MathExpression.ParseError { return error.message } catch { return error.localizedDescription }
        }()
        return VStack(alignment: .leading, spacing: Space.x1) {
            HStack(spacing: Space.x2) {
                Menu {
                    ForEach(TextBox.Tint.allCases) { tint in
                        Button(tint.displayName) { curve.wrappedValue.tint = tint }
                    }
                } label: {
                    Circle().fill(Color(uiColor: curve.wrappedValue.tint.color(onDark: scheme == .dark))).frame(width: 22, height: 22)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("Colour"))
                .accessibilityValue(Text(curve.wrappedValue.tint.displayName))
                if !fromWolfram {
                    Text("y =").foregroundStyle(Color.textSecondary)
                }
                if fromWolfram {
                    Text(text.isEmpty ? String(localized: "Unnamed curve") : text)
                        .font(.body.monospaced())
                        .foregroundStyle(text.isEmpty ? Color.textSecondary : Color.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("graph.function")
                } else {
                TextField("x^2 - 4", text: curve.expression)
                    .font(.body.monospaced())
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .keyboardType(.asciiCapable)
                    .focused($focused, equals: curve.wrappedValue.id)
                    .maniculeField(focused: focused == curve.wrappedValue.id) { focused = curve.wrappedValue.id }
                    .accessibilityIdentifier("graph.function")
                }
                // Only a function typed here can be taken out: a Wolfram curve goes only when its code changes.
                if graph.curves.count > 1, !fromWolfram {
                    Button(role: .destructive) {
                        graph.curves.removeAll { $0.id == curve.wrappedValue.id }
                    } label: {
                        Label("Remove", systemImage: "minus.circle").labelStyle(.iconOnly)
                    }
                    .buttonStyle(.plateIcon)
                }
            }
            if let problem {
                Text(problem).font(.footnote).foregroundStyle(Color.textSecondary).padding(.leading, 52)
            }
        }
    }

    /// A range set by a Wolfram graph's code, shown and not edited.
    private func fixedRange(_ axis: String, _ range: ClosedRange<Double>) -> some View {
        let format = FloatingPointFormatStyle<Double>.number.precision(.significantDigits(1...4))
        return Text("\(axis) from \(range.lowerBound.formatted(format)) to \(range.upperBound.formatted(format))")
            .monospacedDigit()
            .foregroundStyle(Color.ink)
            .accessibilityIdentifier("graph.\(axis).fixed")
    }

    private func rangeRow(_ from: LocalizedStringKey, _ low: Binding<String>, _ to: LocalizedStringKey, _ high: Binding<String>, identifier: String) -> some View {
        HStack(spacing: Space.x2) {
            Text(from)
            TextField("", text: low)
                .keyboardType(.numbersAndPunctuation)
                .maniculeField()
                .frame(maxWidth: 110)
                .accessibilityLabel(Text(from))
                .accessibilityIdentifier("\(identifier).min")
            Text(to)
            TextField("", text: high)
                .keyboardType(.numbersAndPunctuation)
                .maniculeField()
                .frame(maxWidth: 110)
                .accessibilityLabel(Text(to))
                .accessibilityIdentifier("\(identifier).max")
        }
    }
}
