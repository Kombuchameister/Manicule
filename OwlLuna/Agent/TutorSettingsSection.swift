import SwiftUI

/// Settings › Assistant: the Gemini API key, how it helps, the voice and how hard it thinks.
struct TutorSettingsSection: View {
    @AppStorage(TutorSettings.styleKey) private var style = TutorSettings.Style.assistant
    @AppStorage(TutorSettings.voiceKey) private var voice = TutorSettings.defaultVoice
    @AppStorage(TutorSettings.thinksKey) private var thinksHarder = false
    @State private var key = ""
    @State private var hasKey = TutorKey.isSet
    @FocusState private var keyFocused: Bool

    var body: some View {
        SettingsSection("Assistant", note: "The assistant talks with you about the page on screen, using Google's Gemini 4 Live. It sees still pictures of the page, not your camera. As Assistant it answers directly, like a colleague; as Tutor it guides you with hints and questions before giving answers. Get a key at aistudio.google.com/apikey; it stays in this iPad's keychain. On Gemini's free tier, Google may use what you send to improve its products. Think Harder gives better answers to hard problems, more slowly.") {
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
    }
}
