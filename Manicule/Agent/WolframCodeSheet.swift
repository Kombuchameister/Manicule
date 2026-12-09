import SwiftUI
import UIKit

/// The Wolfram Language that produced a result on the page or in the assistant's panel, to read and copy.
struct WolframCodeSheet: View {
    let code: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.x3) {
                    Text("Worked out by the Wolfram Engine on your Mac with this code. The code is complete in itself: paste it into Mathematica or a Wolfram notebook to check the result.")
                        .font(.footnote)
                        .foregroundStyle(Color.textSecondary)
                    Text(code)
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(Color.ink)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Space.x3)
                        .background(Color.ink.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.hairline))
                        .accessibilityIdentifier("wolfram.code")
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
    /// Its side in page points; it sits just outside the box's top right corner.
    static let side: CGFloat = 18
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

/// How the bar shows whether the assistant can use the Wolfram host this session.
struct WolframStatusChip: View {
    let status: TutorSession.WolframStatus
    var problem: String? = nil
    let recheck: () -> Void

    var body: some View {
        Button(action: recheck) {
            HStack(spacing: 5) {
                if status == .checking {
                    ProgressView().controlSize(.mini)
                } else {
                    Circle().fill(status == .available ? Color.green : Color.ink.opacity(0.3)).frame(width: 7, height: 7)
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
        .accessibilityHint(Text("Checks the Wolfram host again."))
        .accessibilityIdentifier("assistant.wolfram")
    }

    private var help: LocalizedStringKey {
        switch status {
        case .available: "Wolfram is available"
        case .checking: "Checking for Wolfram"
        case .unavailable, .notSetUp: "Wolfram isn't available"
        }
    }
}
