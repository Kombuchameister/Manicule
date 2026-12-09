import SwiftUI

/// Settings › Assistant: the Gemini API key, how it helps, the voice, how hard it thinks, and how its marks look.
/// Also shown from the assistant's panel.
struct TutorSettingsSection: View {
    @AppStorage(TutorSettings.styleKey) private var style = TutorSettings.Style.assistant
    @AppStorage(TutorSettings.voiceKey) private var voice = TutorSettings.defaultVoice
    @AppStorage(TutorSettings.liveProviderKey) private var liveProvider = LiveVoiceProvider.gemini
    @AppStorage(TutorSettings.realtimeVoiceKey) private var realtimeVoice = ""
    @AppStorage(TutorSettings.liveModelKey) private var liveModel = ""
    @AppStorage(TutorSettings.liveURLKey) private var liveURL = ""
    @AppStorage(TutorSettings.thinksKey) private var thinksHarder = false
    @AppStorage(TutorSettings.thinkerKey) private var thinker = TutorSettings.Thinker.gemini
    @State private var chatGPT = ChatGPTAuth.saved
    @State private var signingIn = false
    @State private var signInProblem: String?
    @AppStorage(TutorSettings.keptColorKey) private var keptColor = TextBox.Tint.tomato
    @AppStorage(TutorSettings.thicknessKey) private var thickness = TutorSettings.Thickness.medium
    @AppStorage(TutorSettings.textSizeKey) private var textSize = TutorSettings.TextSize.handwriting
    @AppStorage(TutorSettings.faceKey) private var face = TextBox.Face.system
    @State private var key = ""
    @State private var hasKey = TutorKey.isSet
    @FocusState private var keyFocused: Bool
    @AppStorage(WolframHost.addressKey) private var wolframAddress = ""
    @State private var wolframToken = ""
    @State private var hasWolframToken = WolframToken.read() != nil
    @State private var wolframCheck: String?
    @FocusState private var wolframField: WolframField?

    private enum WolframField { case address, token }

    var body: some View {
        SettingsSection("Assistant", note: ChatGPTAuth.isOffered
                        ? "The assistant talks with you about the page on screen, using Google's Gemini 4 Live, OpenAI's Realtime API, or another server that speaks the Realtime protocol, such as xAI's Grok voice at wss://api.x.ai/v1/realtime. It sees still pictures of the page, not your camera. As Assistant it answers directly, like a colleague; as Tutor it guides you with hints and questions before giving answers. Get a key at aistudio.google.com/apikey; it stays in this iPad's keychain. On Gemini's free tier, Google may use what you send to improve its products. With Think Harder on, the assistant hands hard problems to a stronger model that thinks them through, which can take a minute or two: a Gemini model on the same key, or a model you choose on your ChatGPT Plus or Pro plan (GPT-6.2 Sol at high reasoning unless you pick another), counted against that plan's limits."
                        : "The assistant talks with you about the page on screen, using Google's Gemini 4 Live, OpenAI's Realtime API, or another server that speaks the Realtime protocol, such as xAI's Grok voice at wss://api.x.ai/v1/realtime. It sees still pictures of the page, not your camera. As Assistant it answers directly, like a colleague; as Tutor it guides you with hints and questions before giving answers. Get a key at aistudio.google.com/apikey; it stays in this iPad's keychain. On Gemini's free tier, Google may use what you send to improve its products. With Think Harder on, the assistant hands hard problems to a stronger model that thinks them through, which can take a minute or two: a Gemini model on the same key, or the model Ask Your Notes uses when that is OpenAI, Claude or another server.") {
            VStack(alignment: .leading, spacing: Space.x2) {
                Text(hasKey ? "Gemini API Key: saved" : "Gemini API Key")
                HStack(spacing: Space.x2) {
                    SecureField(hasKey ? "Paste a new key to replace it" : "Paste your key", text: $key)
                        .textContentType(.password)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .focused($keyFocused)
                        .maniculeField(focused: keyFocused) { keyFocused = true }
                        .accessibilityIdentifier("settings.tutor.key")
                    Button("Save") {
                        TutorKey.save(key)
                        key = ""
                        keyFocused = false
                        hasKey = TutorKey.isSet
                    }
                    .buttonStyle(.manicule(.secondary, compact: true))
                    .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
                    if hasKey {
                        Button("Remove", role: .destructive) {
                            TutorKey.save("")
                            hasKey = false
                        }
                        .buttonStyle(.manicule(.secondary, compact: true))
                    }
                }
            }
            .padding(.vertical, Space.x2)
            .settingsRow()
            SettingsChoiceRow(title: "Style", value: style.title, selection: $style) {
                ForEach(TutorSettings.Style.allCases) { Text($0.title).tag($0) }
            }
            SettingsChoiceRow(title: "Live Voice", value: liveProvider.title, selection: $liveProvider) {
                ForEach(LiveVoiceProvider.allCases) { Text($0.title).tag($0) }
            }
            if liveProvider == .gemini {
                SettingsChoiceRow(title: "Voice", value: voice, selection: $voice) {
                    ForEach(TutorSettings.voices, id: \.self) { Text($0).tag($0) }
                }
            } else {
                if liveProvider == .openAI {
                    KeyRow(title: "OpenAI API Key", account: nil, provider: .openAI)
                } else {
                    SettingsTextRow(title: "Realtime Server Address", prompt: "wss://api.x.ai/v1/realtime", text: $liveURL,
                                    identifier: "settings.tutor.live.url")
                    KeyRow(title: "Realtime Server Key", account: TutorSettings.liveKeyAccount)
                }
                SettingsTextRow(title: "Realtime Model", prompt: liveProvider.defaultModel.isEmpty ? "grok-voice, gpt-realtime, …" : liveProvider.defaultModel,
                                text: $liveModel, identifier: "settings.tutor.live.model")
                SettingsChoiceRow(title: "Voice", value: TutorSettings.liveVoice, selection: $realtimeVoice) {
                    ForEach(liveProvider.voices, id: \.self) { Text($0).tag($0) }
                }
            }
            Toggle("Think Harder", isOn: $thinksHarder)
                .accessibilityIdentifier("settings.tutor.thinks")
                .settingsRow()
            SettingsChoiceRow(title: "Thinks With", value: shownThinker.title, selection: $thinker) {
                ForEach(TutorSettings.Thinker.offered) { Text($0.title).tag($0) }
            }
            Text(thinksHarder ? "The live voice model hands hard problems to this model and reads out what it found."
                              : "Used only with Think Harder on.")
                .font(.footnote)
                .foregroundStyle(Color.textSecondary)
                .settingsRow()
            if shownThinker == .chatGPT {
                chatGPTRow
                ChatGPTPlanRows(use: .thinkHarder)
                    .id(chatGPT != nil)
            }
        }
        SettingsSection("Wolfram", note: "With a Wolfram host set up, the assistant can work out integrals, series, equations and the like exactly with the Wolfram Engine on your Mac, reached over Tailscale. Start it on the Mac with WolframHost/start.sh, which prints the address and keeps the token in ~/.config/manicule-wolfram/token. The bar shows whether it answered when the session started; tap it to check again. Each result carries a flag that shows the code behind it.") {
            VStack(alignment: .leading, spacing: Space.x2) {
                Text("Address")
                TextField("http://100.x.y.z:8765", text: $wolframAddress)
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
                        Task { wolframCheck = await WolframHost.isAvailable() ? String(localized: "The host answered.") : String(localized: "No answer from the host with this address and token.") }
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

    /// The thinker in use: a chat model no longer offered shows as the provider it stood for.
    private var shownThinker: TutorSettings.Thinker {
        TutorSettings.Thinker.offered.contains(thinker) ? thinker : TutorSettings.thinker
    }

    /// Signed in to ChatGPT, with which plan, or a button to sign in.
    private var chatGPTRow: some View {
        VStack(alignment: .leading, spacing: Space.x2) {
            HStack(spacing: Space.x2) {
                if let chatGPT {
                    Text(chatGPT.plan.map { "ChatGPT: signed in, \($0.capitalized) plan" } ?? "ChatGPT: signed in")
                    Spacer()
                    Button("Sign Out", role: .destructive) {
                        ChatGPTAuth.save(nil)
                        self.chatGPT = nil
                    }
                    .buttonStyle(.manicule(.secondary, compact: true))
                } else {
                    Text("ChatGPT")
                    Spacer()
                    Button(signingIn ? "Signing In…" : "Sign In with ChatGPT") {
                        signingIn = true
                        signInProblem = nil
                        Task {
                            do {
                                chatGPT = try await ChatGPTSignIn().signIn()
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
        .onAppear { chatGPT = ChatGPTAuth.saved }
    }
}
