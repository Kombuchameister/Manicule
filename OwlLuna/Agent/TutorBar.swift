import SwiftUI

/// The tutor's bar over the page while a session is on: what it is doing, what it said last, and its controls.
struct TutorBar: View {
    @Bindable var tutor: TutorSession
    let layer: AgentLayer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: Space.x2) {
            HStack(spacing: Space.x3) {
                status
                Spacer(minLength: Space.x2)
                controls
            }
            if let heard = tutor.studentCaption, tutor.isActive {
                Text("You: \(heard)")
                    .font(.callout)
                    .foregroundStyle(Color.textSecondary)
                    .lineLimit(2)
                    .truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if let caption = tutor.caption, tutor.isActive {
                Text(caption)
                    .font(.callout)
                    .foregroundStyle(Color.ink)
                    .lineLimit(3)
                    .truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel(Text("Tutor said: \(caption)"))
            }
            if let notice = tutor.notice {
                Label(notice, systemImage: "eye")
                    .font(.footnote)
                    .foregroundStyle(Color.textSecondary)
            }
            if case .failed(let message) = tutor.state {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(Color.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, Space.x4)
        .padding(.vertical, Space.x3)
        .frame(maxWidth: 520)
        .background(Color.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color.hairline))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tutor.bar")
    }

    private var status: some View {
        HStack(spacing: Space.x2) {
            Circle()
                .fill(dotColor)
                .frame(width: 10, height: 10)
                .scaleEffect(hearing ? 1 + CGFloat(tutor.micLevel) * 0.9 : 1)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: tutor.micLevel)
                .frame(width: 20, height: 20)
            Text(statusText)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.ink)
        }
        .accessibilityElement(children: .combine)
    }

    /// The dot grows with the voice it hears, so the student can see the microphone works.
    private var hearing: Bool { tutor.state == .listening && !tutor.isMuted }

    private var statusText: LocalizedStringKey {
        switch tutor.state {
        case .off: "Tutor"
        case .connecting: "Connecting…"
        case .listening: tutor.isMuted ? "Muted" : "Listening"
        case .speaking: "Speaking"
        case .failed: "Tutor stopped"
        }
    }

    private var dotColor: Color {
        switch tutor.state {
        case .listening: tutor.isMuted ? .gray : .green
        case .speaking: Color(uiColor: AgentMark.ink)
        case .connecting: .orange
        case .off, .failed: .gray
        }
    }

    @ViewBuilder
    private var controls: some View {
        HStack(spacing: Space.x2) {
            if tutor.isActive {
                iconButton(tutor.isMuted ? "mic.slash.fill" : "mic.fill", label: tutor.isMuted ? "Unmute" : "Mute") { tutor.isMuted.toggle() }
                iconButton("eye", label: "Show the Page") { tutor.lookNow() }
                iconButton(tutor.watchesWriting ? "pencil.and.scribble" : "pencil.slash",
                           label: tutor.watchesWriting ? "Stop Following My Writing" : "Follow My Writing",
                           on: tutor.watchesWriting) { tutor.watchesWriting.toggle() }
            }
            if !layer.isEmpty {
                Button { tutor.keepMarks() } label: { Label("Keep", systemImage: "checkmark") }
                    .buttonStyle(.owlLuna(.secondary, compact: true))
                    .accessibilityLabel(Text("Keep the Tutor's Marks"))
                Button { tutor.dismissMarks() } label: { Label("Dismiss", systemImage: "xmark") }
                    .buttonStyle(.owlLuna(.secondary, compact: true))
                    .accessibilityLabel(Text("Dismiss the Tutor's Marks"))
            }
            if tutor.isActive {
                Button { tutor.stop() } label: { Label("End", systemImage: "stop.fill") }
                    .buttonStyle(.owlLuna(.destructive, compact: true))
                    .accessibilityLabel(Text("End Tutor Session"))
                    .accessibilityIdentifier("tutor.end")
            } else {
                Button { Task { await tutor.start() } } label: { Label("Start", systemImage: "play.fill") }
                    .buttonStyle(.owlLuna(.secondary, compact: true))
                    .accessibilityLabel(Text("Start Tutor Session"))
                if case .failed = tutor.state {
                    iconButton("xmark", label: "Close") { tutor.acknowledgeFailure() }
                }
            }
        }
        .labelStyle(.titleAndIcon)
    }

    private func iconButton(_ symbol: String, label: LocalizedStringKey, on: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: 22, height: 22)
                .foregroundStyle(on ? Color(uiColor: AgentMark.ink) : Color.ink)
        }
        .buttonStyle(.owlLuna(.secondary, compact: true))
        .accessibilityLabel(Text(label))
    }
}

/// The bar's button that starts and ends a tutor session.
struct TutorButton: View {
    let tutor: TutorSession

    var body: some View {
        Button { tutor.toggle() } label: {
            Label(tutor.isActive ? "End Tutor" : "Tutor", systemImage: tutor.isActive ? "person.wave.2.fill" : "person.wave.2")
        }
        .accessibilityIdentifier("editor.tutor")
    }
}
