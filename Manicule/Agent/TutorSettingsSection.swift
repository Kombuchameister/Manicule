import SwiftUI

/// Settings › Wolfram: only the Wolfram host address, token, and health check (no AI model selection).
struct WolframSettingsSection: View {
    @AppStorage(WolframHost.addressKey) private var wolframAddress = ""
    @State private var wolframToken = ""
    @State private var hasWolframToken = WolframToken.read() != nil
    @State private var wolframCheck: String?
    @FocusState private var wolframField: WolframField?

    private enum WolframField { case address, token }

    var body: some View {
        SettingsSection(
            "Wolfram",
            note: "With a Wolfram host set up, the assistant and Check/Compute Maths can work out integrals, series, equations and plots exactly with the Wolfram Engine on your Mac, reached over Tailscale. Start it on the Mac with WolframHost/start.sh, which prints the address and keeps the token in ~/.config/manicule-wolfram/token."
        ) {
            VStack(alignment: .leading, spacing: Space.x2) {
                Text("Address")
                TextField("http://your-mac.your-tailnet.ts.net:8765", text: $wolframAddress)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($wolframField, equals: .address)
                    .maniculeField(focused: wolframField == .address) { wolframField = .address }
                    .accessibilityIdentifier("settings.wolfram.address")
                Text(hasWolframToken ? "Token: saved" : "Token")
                HStack(spacing: Space.x2) {
                    SecureField(hasWolframToken ? "Paste a new token to replace it" : "Paste the host's token", text: $wolframToken)
                        .textContentType(.password)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .focused($wolframField, equals: .token)
                        .maniculeField(focused: wolframField == .token) { wolframField = .token }
                        .accessibilityIdentifier("settings.wolfram.token")
                    Button("Save") {
                        WolframToken.save(wolframToken)
                        wolframToken = ""
                        wolframField = nil
                        hasWolframToken = WolframToken.read() != nil
                    }
                    .buttonStyle(.manicule(.secondary, compact: true))
                    .disabled(wolframToken.trimmingCharacters(in: .whitespaces).isEmpty)
                    if hasWolframToken {
                        Button("Remove", role: .destructive) {
                            WolframToken.save("")
                            hasWolframToken = false
                        }
                        .buttonStyle(.manicule(.secondary, compact: true))
                    }
                }
                HStack(spacing: Space.x2) {
                    Button("Check") {
                        wolframCheck = String(localized: "Checking…")
                        Task { wolframCheck = await WolframHost.problem() ?? String(localized: "The host answered.") }
                    }
                    .buttonStyle(.manicule(.secondary, compact: true))
                    .disabled(!hasWolframToken || wolframAddress.trimmingCharacters(in: .whitespaces).isEmpty)
                    if let wolframCheck {
                        Text(wolframCheck).font(.footnote).foregroundStyle(Color.textSecondary)
                    }
                }
            }
            .padding(.vertical, Space.x2)
            .settingsRow()
        }
    }
}

/// Settings › Assistant & Assistant's Marks: behaviour, voice, Think Harder toggle, and mark styling.
/// Also shown from the assistant's panel.
struct TutorSettingsSection: View {
    @AppStorage(TutorSettings.styleKey) private var style = TutorSettings.Style.assistant
    @AppStorage(TutorSettings.voiceKey) private var voice = TutorSettings.defaultVoice
    @AppStorage(TutorSettings.realtimeVoiceKey) private var realtimeVoice = ""
    @AppStorage(TutorSettings.liveProviderKey) private var liveProviderRaw = ""
    @AppStorage(TutorSettings.thinksKey) private var thinksHarder = false
    @AppStorage(TutorSettings.keptColorKey) private var keptColor = TextBox.Tint.tomato
    @AppStorage(TutorSettings.thicknessKey) private var thickness = TutorSettings.Thickness.medium
    @AppStorage(TutorSettings.textSizeKey) private var textSize = TutorSettings.TextSize.handwriting
    @AppStorage(TutorSettings.faceKey) private var face = TextBox.Face.system

    private var catalog: AIModelCatalog { AIModelCatalog.shared }

    var body: some View {
        let _ = (catalog.revision, liveProviderRaw)
        let activeLiveProvider = TutorSettings.liveProvider

        SettingsSection(
            "Assistant",
            note: "As Assistant it answers directly, like a colleague; as Tutor it guides you with hints and questions before giving answers. With Think Harder on, the assistant hands hard problems to the model selected under AI Models › Think Harder."
        ) {
            SettingsChoiceRow(title: "Style", value: style.title, selection: $style) {
                ForEach(TutorSettings.Style.allCases) { Text($0.title).tag($0) }
            }

            if activeLiveProvider == .gemini {
                SettingsChoiceRow(title: "Voice", value: voice, selection: $voice) {
                    ForEach(TutorSettings.voices, id: \.self) { Text($0).tag($0) }
                }
            } else {
                SettingsChoiceRow(title: "Voice", value: TutorSettings.liveVoice, selection: $realtimeVoice) {
                    ForEach(activeLiveProvider.voices, id: \.self) { Text($0).tag($0) }
                }
            }

            Toggle("Think Harder", isOn: $thinksHarder)
                .accessibilityIdentifier("settings.tutor.thinks")
                .settingsRow()
        }

        SettingsSection(
            "Assistant's Marks",
            note: "What the assistant writes and draws stays red until you keep it, then takes the colour chosen here. Line thickness, text size and font show straight away."
        ) {
            SettingsChoiceRow(title: "Colour When Kept", value: keptColor.displayName, selection: $keptColor) {
                ForEach(TextBox.Tint.allCases) { Text($0.displayName).tag($0) }
            }
            SettingsChoiceRow(title: "Line Thickness", value: thickness.title, selection: $thickness) {
                ForEach(TutorSettings.Thickness.allCases) { Text($0.title).tag($0) }
            }
            SettingsChoiceRow(title: "Text Size", value: textSize.title, selection: $textSize) {
                ForEach(TutorSettings.TextSize.allCases) { Text($0.title).tag($0) }
            }
            SettingsChoiceRow(title: "Font", value: face.displayName, selection: $face) {
                ForEach(TextBox.Face.allCases) { Text($0.displayName).tag($0) }
            }
        }
    }
}
