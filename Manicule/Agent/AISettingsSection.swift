import SwiftUI

/// Settings › AI Models: which model answers questions about the notes and reads handwritten maths, and the keys and
/// addresses that reach them. Gemini's key is the assistant's, set in the section above.
struct AISettingsSection: View {
    @AppStorage(AISettings.chatProviderKey) private var chatProvider = AIProvider.gemini
    @AppStorage(AISettings.mathProviderKey) private var mathProvider = AISettings.defaultMathProvider
    @AppStorage(AISettings.customBaseURLKey) private var customURL = ""

    var body: some View {
        SettingsSection("AI Models", note: ChatGPTAuth.isOffered
                        ? "Ask Your Notes and Math to TeX send your question and the notes it needs straight to the provider chosen here, with your own key or sign-in; nothing goes through anyone else, and Math to TeX never turns to another provider. The ChatGPT plan offers the models and reasoning levels your plan lists once you're signed in. On This iPad keeps everything on the device but can't read handwriting from pictures. Other works with any server that speaks OpenAI's Chat Completions, such as OpenRouter, Ollama, LM Studio, Groq, Mistral or xAI: give its address ending in /v1, the model's name, and a key if it needs one."
                        : "Ask Your Notes and Math to TeX send your question and the notes it needs straight to the provider chosen here, with your own key or sign-in; nothing goes through anyone else, and Math to TeX never turns to another provider. On This iPad keeps everything on the device but can't read handwriting from pictures. Other works with any server that speaks OpenAI's Chat Completions, such as OpenRouter, Ollama, LM Studio, Groq, Mistral or xAI: give its address ending in /v1, the model's name, and a key if it needs one.") {
            SettingsChoiceRow(title: "Ask Your Notes With", value: chatProvider.title, selection: $chatProvider) {
                ForEach(AIProvider.offered) { Text($0.title).tag($0) }
            }
            SettingsChoiceRow(title: "Read Maths With", value: mathProvider.title, selection: $mathProvider) {
                ForEach(AIProvider.offered.filter(\.seesPictures)) { Text($0.title).tag($0) }
            }
            if !mathProvider.isConfigured {
                Text(mathProvider == .chatGPT && ChatGPTAuth.isOffered ? "Sign in to ChatGPT in the Assistant section, or choose a provider that is set up. Math to TeX asks only the one chosen here."
                                              : "\(mathProvider.title) isn't set up yet. Math to TeX asks only the provider chosen here, so set it up or choose one that is.")
                    .font(.footnote)
                    .foregroundStyle(Color.textSecondary)
                    .settingsRow()
            }
            ModelRow(provider: .gemini)
            if ChatGPTAuth.isOffered { ChatGPTPlanRows(use: .notes) }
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

/// The model and reasoning effort one use of the ChatGPT plan asks with, picked from the models the signed-in plan lists.
/// Where the list can't be read the model's name can be typed instead.
struct ChatGPTPlanRows: View {
    let use: ChatGPTPin.Use
    @State private var model = ""
    @State private var effort = ""
    @State private var offered: [ChatGPTPin.Offered] = []
    @State private var problem: String?
    @State private var signedIn = ChatGPTAuth.saved != nil

    private var modelTitle: LocalizedStringKey { use == .notes ? "ChatGPT Plan Model" : "Think Harder Model" }
    private var effortTitle: LocalizedStringKey { use == .notes ? "ChatGPT Plan Reasoning" : "Think Harder Reasoning" }

    private var modelBinding: Binding<String> {
        Binding(get: { model }, set: { new in
            model = new
            UserDefaults.standard.set(new == use.standard.model ? nil : new, forKey: use.modelKey)
            // An effort the new model doesn't offer gives way to the nearest it does.
            let efforts = self.efforts(for: new)
            if !efforts.contains(effort) {
                effortBinding.wrappedValue = efforts.contains(use.standard.effort) ? use.standard.effort : efforts.last ?? use.standard.effort
            }
        })
    }

    private var effortBinding: Binding<String> {
        Binding(get: { effort }, set: { new in
            effort = new
            UserDefaults.standard.set(new == use.standard.effort ? nil : new, forKey: use.effortKey)
        })
    }

    /// The efforts `slug` offers on the plan, or the usual ones while its list is unknown.
    private func efforts(for slug: String) -> [String] {
        let listed = offered.first { $0.slug == slug }?.efforts ?? []
        return listed.isEmpty ? ["low", "medium", "high", "xhigh"] : listed
    }

    var body: some View {
        Group {
            if !signedIn {
                Text(use == .notes ? "Sign in to ChatGPT in the Assistant section to choose the plan's model."
                                   : "Sign in to ChatGPT to choose the model that thinks harder.")
                    .font(.footnote)
                    .foregroundStyle(Color.textSecondary)
                    .settingsRow()
            } else {
                if offered.isEmpty {
                    SettingsTextRow(title: modelTitle, prompt: use.standard.model, text: modelBinding,
                                    identifier: "settings.ai.chatgpt.\(use.rawValue).model")
                } else {
                    SettingsChoiceRow(title: modelTitle, value: offered.first { $0.slug == model }?.name ?? model, selection: modelBinding) {
                        ForEach(offered) { Text($0.name).tag($0.slug) }
                        if !offered.contains(where: { $0.slug == model }) { Text(model).tag(model) }
                    }
                    .accessibilityIdentifier("settings.ai.chatgpt.\(use.rawValue).model")
                }
                SettingsChoiceRow(title: effortTitle, value: effort.capitalized, selection: effortBinding) {
                    let efforts = efforts(for: model)
                    ForEach(efforts, id: \.self) { Text($0.capitalized).tag($0) }
                    if !efforts.contains(effort) { Text(effort.capitalized).tag(effort) }
                }
                .accessibilityIdentifier("settings.ai.chatgpt.\(use.rawValue).effort")
                if let problem {
                    Text("Your plan's list of models couldn't be read (\(problem)); type the model's name instead.")
                        .font(.footnote)
                        .foregroundStyle(Color.textSecondary)
                        .settingsRow()
                }
            }
        }
        .task {
            let pin = use.pin
            model = pin.model
            effort = pin.effort
            signedIn = ChatGPTAuth.saved != nil
            guard signedIn else { return }
            do {
                offered = try await ChatGPTPin.offered()
                problem = nil
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
