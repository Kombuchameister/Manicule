import SwiftUI

/// Settings › Assistant: the Gemini API key, how it helps, the voice, how hard it thinks, and how its marks look.
/// Also shown from the assistant's panel.
struct TutorSettingsSection: View {
    @AppStorage(TutorSettings.styleKey) private var style = TutorSettings.Style.assistant
    @AppStorage(TutorSettings.voiceKey) private var voice = TutorSettings.defaultVoice
    @AppStorage(TutorSettings.thinksKey) private var thinksHarder = false
    @AppStorage(TutorSettings.keptColorKey) private var keptColor = TextBox.Tint.tomato
    @AppStorage(TutorSettings.thicknessKey) private var thickness = TutorSettings.Thickness.medium
    @AppStorage(TutorSettings.textSizeKey) private var textSize = TutorSettings.TextSize.handwriting
    @AppStorage(TutorSettings.faceKey) private var face = TextBox.Face.system
    @State private var key = ""
    @State private var hasKey = TutorKey.isSet
    @FocusState private var keyFocused: Bool

    var body: some View {
        SettingsSection("Assistant", note: "The assistant talks with you about the page on screen, using Google's Gemini 4 Live. It sees still pictures of the page, not your camera. As Assistant it answers directly, like a colleague; as Tutor it guides you with hints and questions before giving answers. Get a key at aistudio.google.com/apikey; it stays in this iPad's keychain. On Gemini's free tier, Google may use what you send to improve its products. With Think Harder on, the assistant hands hard problems to a stronger Gemini model that thinks them through, which can take a minute or two.") {
            VStack(alignment: .leading, spacing: Space.x2) {
                Text(hasKey ? "Gemini API Key: saved" : "Gemini API Key")
                HStack(spacing: Space.x2) {
                    SecureField(hasKey ? "Paste a new key to replace it" : "Paste your key", text: $key)
                        .textContentType(.password)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .focused($keyFocused)
                        .owlLunaField(focused: keyFocused) { keyFocused = true }
                        .accessibilityIdentifier("settings.tutor.key")
                    Button("Save") {
                        TutorKey.save(key)
                        key = ""
                        keyFocused = false
                        hasKey = TutorKey.isSet
                    }
                    .buttonStyle(.owlLuna(.secondary, compact: true))
                    .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
                    if hasKey {
                        Button("Remove", role: .destructive) {
                            TutorKey.save("")
                            hasKey = false
                        }
                        .buttonStyle(.owlLuna(.secondary, compact: true))
                    }
                }
            }
            .padding(.vertical, Space.x2)
            .settingsRow()
            SettingsChoiceRow(title: "Style", value: style.title, selection: $style) {
                ForEach(TutorSettings.Style.allCases) { Text($0.title).tag($0) }
            }
            SettingsChoiceRow(title: "Voice", value: voice, selection: $voice) {
                ForEach(TutorSettings.voices, id: \.self) { Text($0).tag($0) }
            }
            Toggle("Think Harder", isOn: $thinksHarder)
                .accessibilityIdentifier("settings.tutor.thinks")
                .settingsRow()
        }
        SettingsSection("Assistant's Marks", note: "What the assistant writes and draws stays red until you keep it, then takes the colour chosen here. Line thickness, text size and font show straight away.") {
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
