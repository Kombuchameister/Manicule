import SwiftUI
import UIKit

/// A Wolfram result, where it is, and the code that produced it.
struct WolframSource: Identifiable, Equatable {
    let id = UUID()
    let code: String
    var lhs: String? = nil
    /// It finishes the user's own line, so the page shows only the result and `lhs` is what the code computes.
    var finishesLine = false
    /// It is a graph Wolfram plotted, which has no left side.
    var isPlot = false
    /// The box or graph on the page that shows it.
    var item: ItemSelection? = nil
    /// Or the line of the assistant's panel.
    var line: UUID? = nil
}

/// The Wolfram Language that produced a result on the page or in the assistant's panel, to read, copy and change. Run
/// sends the edited code to the Mac and puts the new result where the old one is; Ask the Assistant hands the code to
/// the assistant, to ask for changes by voice.
struct WolframCodeSheet: View {
    let source: WolframSource
    let tutor: TutorSession
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var lhs = ""
    @State private var running = false
    @State private var outcome: (ok: Bool, text: String)?

    private var trimmedLHS: String? {
        let trimmed = lhs.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.x3) {
                    Text("Worked out by the Wolfram Engine on your Mac with this code. The code is complete in itself: change it and run it again, or paste it into Mathematica to check the result.")
                        .font(.footnote)
                        .foregroundStyle(Color.textSecondary)
                    if !source.isPlot {
                        field(source.finishesLine ? String(localized: "What the code computes (TeX)") : String(localized: "Shown before the result (TeX)"),
                              text: $lhs, minHeight: 44, identifier: "wolfram.lhs")
                    }
                    if source.finishesLine {
                        Text("The result finishes your own line, which shows this, so the page shows only the result.")
                            .font(.footnote)
                            .foregroundStyle(Color.textSecondary)
                    }
                    field(String(localized: "Wolfram Language"), text: $code, minHeight: 140, identifier: "wolfram.code")
                    HStack(spacing: Space.x3) {
                        Button {
                            run()
                        } label: {
                            Label(running ? "Running…" : "Run", systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(running || code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("wolfram.run")
                        Button {
                            tutor.discussWolfram(code: code, lhs: trimmedLHS, item: source.item)
                            dismiss()
                        } label: {
                            Label("Ask the Assistant", systemImage: "waveform")
                        }
                        .buttonStyle(.bordered)
                        .disabled(running)
                        .accessibilityIdentifier("wolfram.ask")
                        if running { ProgressView().controlSize(.small) }
                    }
                    if let outcome {
                        Text(outcome.text)
                            .font(.footnote)
                            .foregroundStyle(outcome.ok ? Color.textSecondary : Color.red)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("wolfram.outcome")
                    }
                }
                .padding(Space.x4)
            }
            .navigationTitle(Text("Wolfram Language"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { UIPasteboard.general.string = code } label: { Label("Copy", systemImage: "doc.on.doc") }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear {
            code = source.code
            lhs = source.lhs ?? ""
        }
        .interactiveDismissDisabled(running)
    }

    private func field(_ title: String, text: Binding<String>, minHeight: CGFloat, identifier: String) -> some View {
        VStack(alignment: .leading, spacing: Space.x1) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(Color.textSecondary)
            TextEditor(text: text)
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(Color.ink)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .scrollContentBackground(.hidden)
                .frame(minHeight: minHeight)
                .padding(Space.x2)
                .background(Color.ink.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.hairline))
                .accessibilityLabel(Text(title))
                .accessibilityIdentifier(identifier)
        }
    }

    private func run() {
        running = true
        outcome = nil
        let code = code, lhs = trimmedLHS
        Task {
            defer { running = false }
            do {
                let messages = try await tutor.rerunWolfram(code: code, lhs: lhs, item: source.item, line: source.line)
                let place = source.item == nil ? String(localized: "Updated in the panel.") : String(localized: "Updated on the page. Undo puts the old result back.")
                outcome = (true, ([place] + messages).joined(separator: "\n"))
            } catch {
                outcome = (false, error.localizedDescription)
            }
        }
    }
}

/// The small flag on a result a Wolfram host worked out: tapped, it shows the code.
struct WolframFlag: View {
    var body: some View {
        Image(systemName: "function")
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 20, height: 20)
            .background(Color(uiColor: WolframFlagArt.color), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

/// The flag as drawn beside a text box on the page.
enum WolframFlagArt {
    static let color = UIColor(red: 0.80, green: 0.27, blue: 0.16, alpha: 1)
    /// Its side in page points; it sits just outside the box's top right corner. At 11 it was too small to see or hit.
    static let side: CGFloat = 22
    static let gap: CGFloat = 3

    /// The flag's rect in the item's own unturned frame, with the item's top left at the origin.
    static func rect(itemSize: CGSize) -> CGRect {
        CGRect(x: itemSize.width + gap, y: 0, width: side, height: side)
    }

    static func image(side: CGFloat) -> UIImage? {
        let config = UIImage.SymbolConfiguration(pointSize: side * 0.55, weight: .bold)
        guard let symbol = UIImage(systemName: "function", withConfiguration: config)?.withTintColor(.white, renderingMode: .alwaysOriginal) else { return nil }
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { _ in
            color.setFill()
            UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: side, height: side), cornerRadius: side * 0.25).fill()
            let s = symbol.size
            symbol.draw(at: CGPoint(x: (side - s.width) / 2, y: (side - s.height) / 2))
        }
    }
}

/// The bar's switch for Wolfram: off at the start of each session; on starts the host on the Mac if it has stopped.
struct WolframStatusChip: View {
    let status: TutorSession.WolframStatus
    var problem: String? = nil
    /// Code is running on the Mac: the dot turns the assistant's colour and breathes.
    var computing = false
    let toggle: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 5) {
                if status == .starting {
                    ProgressView().controlSize(.mini)
                } else if computing && !reduceMotion {
                    dot.phaseAnimator([1.0, 0.25]) { dot, fade in dot.opacity(fade) } animation: { _ in .easeInOut(duration: 0.6) }
                } else {
                    dot
                }
                Text("Wolfram").font(.caption.weight(.medium))
                    .foregroundStyle(status == .available ? Color.ink : Color.textSecondary)
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(Color.ink.opacity(0.06), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(Text(help))
        .accessibilityLabel(Text(help))
        .accessibilityValue(Text(status == .unavailable ? problem ?? "" : ""))
        .accessibilityHint(Text(status == .available ? "Stops Wolfram on your Mac." : "Starts Wolfram on your Mac and lets the assistant use it."))
        .accessibilityAddTraits(status == .available ? .isSelected : [])
        .accessibilityIdentifier("assistant.wolfram")
    }

    private var dot: some View {
        Circle().fill(computing ? Color(uiColor: AgentMark.ink)
                      : status == .available ? Color.green : status == .unavailable ? Color.red.opacity(0.7) : Color.ink.opacity(0.3))
            .frame(width: 7, height: 7)
    }

    private var help: LocalizedStringKey {
        if computing { return "Wolfram is computing on your Mac" }
        return switch status {
        case .available: "Wolfram is running on your Mac"
        case .starting: "Starting Wolfram on your Mac"
        case .off: "Wolfram isn't running"
        case .unavailable, .notSetUp: "Wolfram isn't available"
        }
    }
}
