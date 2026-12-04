import SwiftUI

/// Settings › AI Models: which model answers questions about the notes and reads handwritten maths, and the keys and
/// addresses that reach them. Gemini's key is the assistant's, set in the section above.
struct AISettingsSection: View {
    @AppStorage(AISettings.chatProviderKey) private var chatProvider = AIProvider.gemini
    @AppStorage(AISettings.mathProviderKey) private var mathProvider = AIProvider.chatGPT
    @AppStorage(AISettings.customBaseURLKey) private var customURL = ""

    var body: some View {
        SettingsSection("AI Models", note: "Ask Your Notes and Math to TeX send your question and the notes it needs straight to the provider chosen here, with your own key or sign-in; nothing goes through anyone else. On This iPad keeps everything on the device but can't read handwriting from pictures. Other works with any server that speaks OpenAI's Chat Completions, such as OpenRouter, Ollama, LM Studio, Groq, Mistral or xAI: give its address ending in /v1, the model's name, and a key if it needs one.") {
            SettingsChoiceRow(title: "Ask Your Notes With", value: chatProvider.title, selection: $chatProvider) {
                ForEach(AIProvider.allCases) { Text($0.title).tag($0) }
            }
            SettingsChoiceRow(title: "Read Maths With", value: mathProvider.title, selection: $mathProvider) {
                ForEach(AIProvider.allCases.filter(\.seesPictures)) { Text($0.title).tag($0) }
            }
            if !mathProvider.isConfigured {
                Text(mathProvider == .chatGPT ? "Sign in to ChatGPT in the Assistant section, or set up another provider."
                                              : "\(mathProvider.title) isn't set up yet; Math to TeX will use another provider that is.")
                    .font(.footnote)
                    .foregroundStyle(Color.textSecondary)
                    .settingsRow()
            }
            ModelRow(provider: .gemini)
            KeyRow(title: "OpenAI API Key", account: nil, provider: .openAI)
            ModelRow(provider: .openAI)
            KeyRow(title: "Anthropic API Key", account: nil, provider: .anthropic)
            ModelRow(provider: .anthropic)
            SettingsTextRow(title: "Other Server Address", prompt: "https://openrouter.ai/api/v1", text: $customURL, identifier: "settings.ai.custom.url")
            ModelRow(provider: .custom)
            KeyRow(title: "Other Server Key", account: nil, provider: .custom)
        }
    }
}

/// The model a provider uses, blank for its default.
private struct ModelRow: View {
    let provider: AIProvider
    @State private var text = ""

    var body: some View {
        SettingsTextRow(title: provider == .custom ? "Other Server Model" : "\(provider.title) Model",
                        prompt: provider.defaultModel.isEmpty ? "llama3.3, openai/gpt-5, …" : provider.defaultModel,
                        text: Binding(get: { text }, set: { text = $0; UserDefaults.standard.set($0, forKey: AISettings.modelKey(provider)) }),
                        identifier: "settings.ai.model.\(provider.rawValue)")
            .onAppear { text = UserDefaults.standard.string(forKey: AISettings.modelKey(provider)) ?? "" }
    }
}

/// A key kept in the keychain: whether one is saved, a field to paste a new one, and a way to remove it.
struct KeyRow: View {
    let title: LocalizedStringKey
    /// A keychain entry of its own, or nil for the provider's.
    let account: String?
    var provider: AIProvider?
    @State private var key = ""
    @State private var hasKey = false
    @FocusState private var focused: Bool

    private func read() -> Bool {
        if let account { return AIKeys.read(account: account) != nil }
        return provider.flatMap(AIKeys.read) != nil
    }

    private func save(_ value: String) {
        if let account { AIKeys.save(value, account: account) } else if let provider { AIKeys.save(value, for: provider) }
        hasKey = read()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.x2) {
            HStack(spacing: Space.x1) {
                Text(title)
                if hasKey { Text("saved").foregroundStyle(Color.textSecondary) }
            }
            HStack(spacing: Space.x2) {
                SecureField(hasKey ? "Paste a new key to replace it" : "Paste your key", text: $key)
                    .textContentType(.password)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($focused)
                    .maniculeField(focused: focused) { focused = true }
                Button("Save") {
                    save(key)
                    key = ""
                    focused = false
                }
                .buttonStyle(.manicule(.secondary, compact: true))
                .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
                if hasKey {
                    Button("Remove", role: .destructive) { save("") }
                        .buttonStyle(.manicule(.secondary, compact: true))
                }
            }
        }
        .padding(.vertical, Space.x2)
        .settingsRow()
        .onAppear { hasKey = read() }
    }
}

/// A short line of text, such as a model's name or a server's address.
struct SettingsTextRow: View {
    let title: LocalizedStringKey
    let prompt: String
    @Binding var text: String
    var identifier = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Space.x2) {
            Text(title)
            TextField(prompt, text: $text)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                .focused($focused)
                .maniculeField(focused: focused) { focused = true }
                .accessibilityIdentifier(identifier)
        }
        .padding(.vertical, Space.x2)
        .settingsRow()
    }
}
