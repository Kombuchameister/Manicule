import SwiftUI

/// Settings › AI Providers: API keys, OAuth sign-ins, and custom server endpoints in one place.
struct AIProvidersSettingsSection: View {
    @AppStorage(AISettings.customBaseURLKey) private var customURL = ""
    @AppStorage(TutorSettings.liveURLKey) private var liveURL = ""
    @State private var chatGPT = ChatGPTAuth.saved
    @State private var signingIn = false
    @State private var signInProblem: String?
    @State private var showsCustom = false
    @State private var settledCustomURL: String?
    @State private var settledLiveURL: String?

    var body: some View {
        SettingsSection(
            "AI Providers",
            note: ChatGPTAuth.isOffered
                ? "Connect the providers you want to use across Manicule. API keys and sign-in tokens stay in this device's keychain and requests go straight from this device to your chosen provider. Get a Gemini key at aistudio.google.com/apikey."
                : "Connect the providers you want to use across Manicule. API keys stay in this device's keychain and requests go straight from this device to your chosen provider. Get a Gemini key at aistudio.google.com/apikey."
        ) {
            KeyRow(title: "Gemini API Key", account: nil, provider: .gemini, identifier: "settings.tutor.key") {
                AIModelCatalog.shared.credentialsChanged(for: .gemini)
            }

            if ChatGPTAuth.isOffered {
                chatGPTRow
            }

            KeyRow(title: "OpenAI API Key", account: nil, provider: .openAI, identifier: "settings.ai.openai.key") {
                AIModelCatalog.shared.credentialsChanged(for: .openAI)
            }

            KeyRow(title: "Anthropic API Key", account: nil, provider: .anthropic, identifier: "settings.ai.anthropic.key") {
                AIModelCatalog.shared.credentialsChanged(for: .anthropic)
            }

            DisclosureGroup("Custom Servers", isExpanded: $showsCustom) {
                VStack(alignment: .leading, spacing: Space.x3) {
                    Text("OpenAI-Compatible (OpenRouter, Ollama, LM Studio, Groq, xAI)")
                        .font(.footnote)
                        .foregroundStyle(Color.textSecondary)
                        .padding(.top, Space.x2)
                    InlineTextField(
                        title: "Server Address",
                        prompt: "https://openrouter.ai/api/v1",
                        text: $customURL,
                        identifier: "settings.ai.custom.url"
                    )
                    InlineKeyField(title: "Server Key", account: nil, provider: .custom) {
                        AIModelCatalog.shared.credentialsChanged(for: .custom)
                    }

                    Divider().padding(.vertical, Space.x1)

                    Text("Realtime-Compatible Voice Server (e.g. xAI Grok Voice)")
                        .font(.footnote)
                        .foregroundStyle(Color.textSecondary)
                    InlineTextField(
                        title: "Realtime Server Address",
                        prompt: "wss://api.x.ai/v1/realtime",
                        text: $liveURL,
                        identifier: "settings.tutor.live.url"
                    )
                    InlineKeyField(title: "Realtime Server Key", account: TutorSettings.liveKeyAccount) {
                        AIModelCatalog.shared.credentialsChanged(liveCustom: true)
                    }
                }
                .padding(.bottom, Space.x1)
            }
            .padding(.vertical, Space.x1)
            .settingsRow()
        }
        .onAppear {
            chatGPT = ChatGPTAuth.saved
            if !customURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !liveURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || AIKeys.read(.custom) != nil
                || AIKeys.read(account: TutorSettings.liveKeyAccount) != nil {
                showsCustom = true
            }
            if settledCustomURL == nil { settledCustomURL = customURL }
            if settledLiveURL == nil { settledLiveURL = liveURL }
        }
        .task(id: customURL) {
            guard let previous = settledCustomURL, previous != customURL else {
                settledCustomURL = customURL
                return
            }
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            settledCustomURL = customURL
            AIModelCatalog.shared.credentialsChanged(for: .custom)
        }
        .task(id: liveURL) {
            guard let previous = settledLiveURL, previous != liveURL else {
                settledLiveURL = liveURL
                return
            }
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            settledLiveURL = liveURL
            AIModelCatalog.shared.credentialsChanged(liveCustom: true)
        }
    }

    private var chatGPTRow: some View {
        VStack(alignment: .leading, spacing: Space.x2) {
            HStack(spacing: Space.x2) {
                if let chatGPT {
                    Text(chatGPT.plan.map { "ChatGPT Plan: signed in (\($0.capitalized))" } ?? "ChatGPT Plan: signed in")
                    Spacer()
                    Button("Sign Out", role: .destructive) {
                        ChatGPTAuth.save(nil)
                        self.chatGPT = nil
                        AIModelCatalog.shared.credentialsChanged(for: .chatGPT)
                    }
                    .buttonStyle(.manicule(.secondary, compact: true))
                } else {
                    Text("ChatGPT Plan")
                    Spacer()
                    Button(signingIn ? "Signing In…" : "Sign In with ChatGPT") {
                        signingIn = true
                        signInProblem = nil
                        Task {
                            do {
                                chatGPT = try await ChatGPTSignIn().signIn()
                                AIModelCatalog.shared.credentialsChanged(for: .chatGPT)
                            } catch {
                                signInProblem = error.localizedDescription
                            }
                            signingIn = false
                        }
                    }
                    .buttonStyle(.manicule(.secondary, compact: true))
                    .disabled(signingIn)
                    .accessibilityIdentifier("settings.tutor.chatgpt.signIn")
                }
            }
            if let signInProblem {
                Text(signInProblem).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, Space.x2)
        .settingsRow()
    }
}

/// Settings › AI Models: Provider and Model dropdowns for every AI role, with brief role explanations and API call log.
struct AIModelsSettingsSection: View {
    @AppStorage(TutorSettings.liveProviderKey) private var liveProviderRaw = ""
    @AppStorage(AISettings.customBaseURLKey) private var customURL = ""
    @AppStorage(TutorSettings.liveURLKey) private var liveURL = ""
    @State private var selectionRevision = 0

    private var catalog: AIModelCatalog { AIModelCatalog.shared }
    private var usageLog: AIUsageLog { AIUsageLog.shared }

    private var recentCallCount: Int {
        usageLog.entries(in: .last24Hours).count
    }

    private var allVisibleErrors: [String] {
        var seen: Set<String> = []
        var list: [String] = []
        let buckets: [AIModelBucket] = [.geminiStandard, .chatGPT, .openAIStandard, .anthropic, .custom]
        for bucket in buckets {
            if let error = catalog.error(for: bucket), seen.insert(error).inserted {
                list.append(error)
            }
        }
        return list
    }

    var body: some View {
        // Touch observable triggers so changes in AI Providers refresh configured dropdowns right away.
        let _ = (catalog.revision, selectionRevision, liveProviderRaw, customURL, liveURL)

        SettingsSection(
            "AI Models",
            note: "Choose which configured provider and model handles each role. Only providers connected in AI Providers above appear in each Provider menu, and each Model menu lists the models available from that provider."
        ) {
            liveAssistantBlock

            ForEach(AIUse.allCases) { use in
                useBlock(for: use)
            }

            refreshRow

            NavigationLink {
                AIUsageLogView()
            } label: {
                HStack(spacing: Space.x3) {
                    Label("API Call Log", systemImage: "list.bullet.rectangle")
                    Spacer(minLength: Space.x2)
                    Text(recentCallCount == 0
                         ? String(localized: "No calls today")
                         : String(localized: "\(recentCallCount) today"))
                        .font(.subheadline)
                        .foregroundStyle(Color.textSecondary)
                    SettingsRowGlyph(systemName: "chevron.forward")
                }
            }
            .buttonStyle(.settingsRow)
            .accessibilityIdentifier("settings.ai.usageLog.link")
        }
        .task {
            await catalog.loadAllConfigured()
        }
    }

    // MARK: - Role Blocks

    private var liveAssistantBlock: some View {
        let configured = TutorSettings.configuredLiveProviders
        let selected = TutorSettings.liveProvider
        let isReady = selected.isConfigured
        let bucket: AIModelBucket = switch selected {
        case .gemini: .geminiLive
        case .openAI: .openAILive
        case .custom: .customLive
        }
        let options = catalog.options(for: bucket)
        let currentModel = TutorSettings.liveModelID(for: selected)
        let isLoading = catalog.loading.contains(bucket)

        return VStack(alignment: .leading, spacing: Space.x2) {
            VStack(alignment: .leading, spacing: Space.x1) {
                Text("Live Assistant")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.ink)
                Text("Real-time spoken conversation while viewing the active page. Lists live voice and Realtime models offered by the chosen provider.")
                    .font(.footnote)
                    .foregroundStyle(Color.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            InlineChoiceRow(
                title: "Provider",
                value: configured.isEmpty
                    ? String(localized: "None configured")
                    : (isReady ? selected.title : String(localized: "Choose Provider")),
                disabled: configured.isEmpty,
                selection: Binding(
                    get: { selected },
                    set: { newValue in
                        TutorSettings.setLiveProvider(newValue)
                        liveProviderRaw = newValue.rawValue
                        selectionRevision &+= 1
                    }
                )
            ) {
                ForEach(configured) { provider in
                    Text(provider.title).tag(provider)
                }
            }
            .accessibilityIdentifier("settings.ai.live.provider")

            if isReady {
                if selected == .custom && options.isEmpty {
                    InlineTextField(
                        title: "Model",
                        prompt: "grok-voice, gpt-realtime, …",
                        text: Binding(
                            get: { currentModel },
                            set: {
                                TutorSettings.setLiveModel($0, for: selected)
                                selectionRevision &+= 1
                            }
                        ),
                        identifier: "settings.ai.live.model"
                    )
                } else {
                    InlineChoiceRow(
                        title: "Model",
                        value: options.first { $0.id == currentModel }?.name
                            ?? (currentModel.isEmpty ? String(localized: "Choose Model") : currentModel),
                        isBusy: isLoading,
                        selection: Binding(
                            get: { currentModel },
                            set: {
                                TutorSettings.setLiveModel($0, for: selected)
                                selectionRevision &+= 1
                            }
                        )
                    ) {
                        ForEach(options) { option in
                            Text(option.name).tag(option.id)
                        }
                        if !currentModel.isEmpty && !options.contains(where: { $0.id == currentModel }) {
                            Text(currentModel).tag(currentModel)
                        }
                    }
                    .accessibilityIdentifier("settings.ai.live.model")
                }

                if selected == .gemini && TutorSettings.liveModelSupportsThinkingLevel(currentModel) {
                    let defaultLevel = TutorSettings.defaultGeminiLiveThinkingLevel
                    let currentLevel = TutorSettings.geminiLiveThinkingLevel
                    InlineChoiceRow(
                        title: "Reasoning",
                        value: currentLevel.label(defaultLevel: defaultLevel),
                        selection: Binding(
                            get: { currentLevel },
                            set: { newLevel in
                                TutorSettings.setGeminiLiveThinkingLevel(newLevel)
                                selectionRevision &+= 1
                            }
                        )
                    ) {
                        ForEach(GeminiThinkingLevel.allCases) { level in
                            Text(level.label(defaultLevel: defaultLevel)).tag(level)
                        }
                    }
                    .accessibilityIdentifier("settings.ai.live.gemini.thinking")
                }
            } else {
                Text("Connect Gemini, OpenAI, or a Realtime server in AI Providers above.")
                    .font(.footnote)
                    .foregroundStyle(Color.textSecondary)
            }
        }
        .padding(.vertical, Space.x2)
        .settingsRow()
    }

    private func useBlock(for use: AIUse) -> some View {
        let configured = AISettings.configuredProviders(for: use)
        let selected = AISettings.provider(for: use)
        let isReady = selected.isConfigured && AISettings.eligibleProviders(for: use).contains(selected)
        let bucket = Self.bucket(for: selected)
        let options = bucket.map { catalog.options(for: $0) } ?? []
        let currentModel = AISettings.model(for: use, provider: selected)
        let isLoading = bucket.map { catalog.loading.contains($0) } ?? false

        return VStack(alignment: .leading, spacing: Space.x2) {
            VStack(alignment: .leading, spacing: Space.x1) {
                Text(use.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.ink)
                Text(use.explanation)
                    .font(.footnote)
                    .foregroundStyle(Color.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            InlineChoiceRow(
                title: "Provider",
                value: configured.isEmpty
                    ? String(localized: "None configured")
                    : (isReady ? selected.title : String(localized: "Choose Provider")),
                disabled: configured.isEmpty,
                selection: Binding(
                    get: { selected },
                    set: { newValue in
                        AISettings.setProvider(newValue, for: use)
                        selectionRevision &+= 1
                    }
                )
            ) {
                ForEach(configured) { provider in
                    Text(provider.title).tag(provider)
                }
            }
            .accessibilityIdentifier("settings.ai.\(use.rawValue).provider")

            if isReady {
                if selected == .onDevice {
                    HStack {
                        Text("Model").foregroundStyle(Color.ink)
                        Spacer()
                        Text("Apple Intelligence")
                            .font(.subheadline)
                            .foregroundStyle(Color.textSecondary)
                    }
                    .frame(minHeight: 36)
                } else if options.isEmpty {
                    InlineTextField(
                        title: "Model",
                        prompt: use.defaultModel(for: selected).isEmpty
                            ? "llama3.3, openai/gpt-5, …"
                            : use.defaultModel(for: selected),
                        text: Binding(
                            get: { currentModel },
                            set: {
                                AISettings.setModel($0, for: use, provider: selected)
                                selectionRevision &+= 1
                            }
                        ),
                        identifier: "settings.ai.\(use.rawValue).model"
                    )
                } else {
                    InlineChoiceRow(
                        title: "Model",
                        value: options.first { $0.id == currentModel }?.name
                            ?? (currentModel.isEmpty ? String(localized: "Choose Model") : currentModel),
                        isBusy: isLoading,
                        selection: Binding(
                            get: { currentModel },
                            set: { newModel in
                                AISettings.setModel(newModel, for: use, provider: selected)
                                if selected == .chatGPT {
                                    adjustChatGPTEffortIfNeeded(use: use.chatGPTUse, modelSlug: newModel, options: options)
                                }
                                selectionRevision &+= 1
                            }
                        )
                    ) {
                        ForEach(options) { option in
                            Text(option.name).tag(option.id)
                        }
                        if !currentModel.isEmpty && !options.contains(where: { $0.id == currentModel }) {
                            Text(currentModel).tag(currentModel)
                        }
                    }
                    .accessibilityIdentifier("settings.ai.\(use.rawValue).model")
                }

                if selected == .chatGPT {
                    chatGPTEffortRow(for: use.chatGPTUse, modelSlug: currentModel, options: options)
                } else if selected == .gemini {
                    let defaultLevel = AISettings.defaultGeminiThinkingLevel(for: use)
                    let currentLevel = AISettings.geminiThinkingLevel(for: use)
                    InlineChoiceRow(
                        title: "Reasoning",
                        value: currentLevel.label(defaultLevel: defaultLevel),
                        selection: Binding(
                            get: { currentLevel },
                            set: { newLevel in
                                AISettings.setGeminiThinkingLevel(newLevel, for: use)
                                selectionRevision &+= 1
                            }
                        )
                    ) {
                        ForEach(GeminiThinkingLevel.allCases) { level in
                            Text(level.label(defaultLevel: defaultLevel)).tag(level)
                        }
                    }
                    .accessibilityIdentifier("settings.ai.\(use.rawValue).gemini.thinking")
                }
            } else {
                Text("Connect a compatible provider in AI Providers above.")
                    .font(.footnote)
                    .foregroundStyle(Color.textSecondary)
            }
        }
        .padding(.vertical, Space.x2)
        .settingsRow()
    }

    private func chatGPTEffortRow(
        for chatGPTUse: ChatGPTPin.Use,
        modelSlug: String,
        options: [AIModelOption]
    ) -> some View {
        let efforts = Self.efforts(for: modelSlug, in: options)
        let currentEffort = chatGPTUse.pin.effort
        func effortLabel(_ effort: String) -> String {
            effort == chatGPTUse.standard.effort
                ? String(localized: "\(effort.capitalized) (Default)")
                : effort.capitalized
        }
        return InlineChoiceRow(
            title: "Reasoning",
            value: effortLabel(currentEffort),
            selection: Binding(
                get: { currentEffort },
                set: { newEffort in
                    UserDefaults.standard.set(
                        newEffort == chatGPTUse.standard.effort ? nil : newEffort,
                        forKey: chatGPTUse.effortKey
                    )
                    selectionRevision &+= 1
                }
            )
        ) {
            ForEach(efforts, id: \.self) { Text(effortLabel($0)).tag($0) }
            if !efforts.contains(currentEffort) {
                Text(effortLabel(currentEffort)).tag(currentEffort)
            }
        }
        .accessibilityIdentifier("settings.ai.chatgpt.\(chatGPTUse.rawValue).effort")
    }

    private func adjustChatGPTEffortIfNeeded(
        use: ChatGPTPin.Use,
        modelSlug: String,
        options: [AIModelOption]
    ) {
        let efforts = Self.efforts(for: modelSlug, in: options)
        let current = use.pin.effort
        guard !efforts.contains(current) else { return }
        let fallback = efforts.contains(use.standard.effort) ? use.standard.effort : (efforts.last ?? use.standard.effort)
        UserDefaults.standard.set(fallback == use.standard.effort ? nil : fallback, forKey: use.effortKey)
    }

    private static func efforts(for slug: String, in options: [AIModelOption]) -> [String] {
        let listed = options.first { $0.id == slug }?.efforts ?? []
        return listed.isEmpty ? ["low", "medium", "high", "xhigh"] : listed
    }

    private static func bucket(for provider: AIProvider) -> AIModelBucket? {
        switch provider {
        case .gemini: .geminiStandard
        case .chatGPT: .chatGPT
        case .openAI: .openAIStandard
        case .anthropic: .anthropic
        case .custom: .custom
        case .onDevice: nil
        }
    }

    private var refreshRow: some View {
        let anyLoading = !catalog.loading.isEmpty
        return VStack(alignment: .leading, spacing: Space.x2) {
            HStack(spacing: Space.x3) {
                Button {
                    Task { await catalog.loadAllConfigured(force: true) }
                } label: {
                    Label("Refresh Available Models", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.manicule(.secondary, compact: true))
                .disabled(anyLoading)
                .accessibilityIdentifier("settings.ai.models.refresh")
                if anyLoading {
                    ProgressView().controlSize(.small)
                }
            }
            if !allVisibleErrors.isEmpty {
                Text("Some model lists couldn't be refreshed: \(allVisibleErrors.joined(separator: " "))")
                    .font(.footnote)
                    .foregroundStyle(Color.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, Space.x1)
        .settingsRow()
    }
}

// MARK: - Shared Settings Controls

/// A picker chip styled like `SettingsChoiceRow` for embedding inside a multi-row role block without double padding.
private struct InlineChoiceRow<Value: Hashable, Options: View>: View {
    let title: LocalizedStringKey
    let value: String
    var disabled = false
    var isBusy = false
    @Binding var selection: Value
    @ViewBuilder var options: Options
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private let chip = RoundedRectangle.plate

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: Space.x3))
        layout {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(Color.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: Space.x2) {
                if isBusy {
                    ProgressView().controlSize(.small)
                }
                if disabled {
                    Text(value)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.textSecondary)
                        .padding(.horizontal, Space.x3)
                        .padding(.vertical, Space.x1)
                        .frame(minHeight: 34)
                        .background(Color.well, in: chip)
                        .overlay { chip.strokeBorder(Color.hairline) }
                } else {
                    ManiculeMenu(Text(title)) {
                        ManiculePicker(selection: $selection) { options }
                    } label: {
                        HStack(spacing: Space.x2) {
                            Text(value)
                                .multilineTextAlignment(.leading)
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .imageScale(.small)
                                .foregroundStyle(Color.textSecondary)
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.ink)
                        .padding(.horizontal, Space.x3)
                        .padding(.vertical, Space.x1)
                        .frame(minHeight: 34)
                        .background(Color.well, in: chip)
                        .overlay { chip.strokeBorder(Color.hairline) }
                        .frame(minHeight: 40)
                        .contentShape(Rectangle())
                        .hoverPlate(chip)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(title))
                    .accessibilityValue(Text(value))
                }
            }
        }
    }
}

private struct InlineTextField: View {
    let title: LocalizedStringKey
    let prompt: String
    @Binding var text: String
    var identifier = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Space.x1) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(Color.textSecondary)
            TextField(prompt, text: $text)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                .focused($focused)
                .maniculeField(focused: focused) { focused = true }
                .accessibilityIdentifier(identifier)
        }
    }
}

private struct InlineKeyField: View {
    let title: LocalizedStringKey
    let account: String?
    var provider: AIProvider?
    var onChange: (() -> Void)? = nil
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
        onChange?()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.x1) {
            HStack(spacing: Space.x1) {
                Text(title).font(.subheadline).foregroundStyle(Color.textSecondary)
                if hasKey { Text("saved").font(.subheadline).foregroundStyle(Color.textSecondary) }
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
        .onAppear { hasKey = read() }
    }
}

/// A key kept in the keychain: whether one is saved, a field to paste a new one, and a way to remove it.
struct KeyRow: View {
    let title: LocalizedStringKey
    /// A keychain entry of its own, or nil for the provider's.
    let account: String?
    var provider: AIProvider?
    var identifier = ""
    var onChange: (() -> Void)? = nil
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
        onChange?()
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
                    .accessibilityIdentifier(identifier)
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
