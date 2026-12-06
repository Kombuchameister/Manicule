import Foundation
import Security

/// The Gemini API key, kept in this device's keychain. It never leaves the device except to Google's API.
enum TutorKey {
    private static let service = "com.manicule.tutor"
    private static let account = "gemini-api-key"

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    static var isSet: Bool { read() != nil }

    static func read() -> String? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
              let key = String(data: data, encoding: .utf8), !key.isEmpty else { return nil }
        return key
    }

    @discardableResult
    static func save(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        SecItemDelete(query as CFDictionary)
        guard !trimmed.isEmpty else { return true }
        var item = query
        item[kSecValueData as String] = Data(trimmed.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}

/// The assistant's choices in Settings.
enum TutorSettings {
    /// How it helps: as a colleague who answers, or as a tutor who guides.
    enum Style: String, CaseIterable, Identifiable {
        case assistant, tutor
        var id: String { rawValue }
        var title: String {
            switch self {
            case .assistant: String(localized: "Assistant")
            case .tutor: String(localized: "Tutor")
            }
        }
    }

    static let styleKey = "tutor.style"
    static var style: Style { UserDefaults.standard.string(forKey: styleKey).flatMap(Style.init) ?? .assistant }
    static let voiceKey = "tutor.voice"
    static let thinksKey = "tutor.thinksHarder"
    static let voices = ["Puck", "Kore", "Charon", "Aoede", "Fenrir", "Leda", "Orus", "Zephyr"]
    static let defaultVoice = "Puck"
    static let model = "models/gemini-4-live"

    static var voice: String { UserDefaults.standard.string(forKey: voiceKey) ?? defaultVoice }
    static var thinksHarder: Bool { UserDefaults.standard.bool(forKey: thinksKey) }

    /// Who does Think Harder's thinking: a Gemini model on the same key, a model on the user's ChatGPT plan, or the chat model.
    /// None of them is the live voice model, which only hands the question over.
    enum Thinker: String, CaseIterable, Identifiable {
        case gemini, chatGPT
        /// The model chosen for Ask Your Notes in Settings › AI Models, when that is OpenAI, Claude or a compatible server.
        case chatModel
        var id: String { rawValue }
        var title: String {
            switch self {
            case .gemini: String(localized: "Gemini Pro")
            case .chatGPT: String(localized: "ChatGPT Plan (\(ChatGPTPin.thinkHarder.model))")
            case .chatModel: String(localized: "Ask Your Notes Model (\(AISettings.chatProvider.title))")
            }
        }

        /// The chat model is offered only when it is a third choice: when Ask Your Notes uses Gemini or the ChatGPT plan it
        /// would repeat one of the others, and Apple's model on the iPad is too small to think problems through.
        static var offered: [Thinker] {
            let offered: [Thinker] = switch AISettings.chatProvider {
            case .gemini, .chatGPT, .onDevice: [.gemini, .chatGPT]
            case .openAI, .anthropic, .custom: allCases
            }
            return offered.filter { $0 != .chatGPT || ChatGPTAuth.isOffered }
        }
    }

    static let thinkerKey = "tutor.thinker"
    /// The thinker chosen; a chat model that is no longer offered falls back to the provider it stood for.
    static var thinker: Thinker {
        let chosen = UserDefaults.standard.string(forKey: thinkerKey).flatMap(Thinker.init) ?? .gemini
        guard !Thinker.offered.contains(chosen) else { return chosen }
        return AISettings.chatProvider == .chatGPT && ChatGPTAuth.isOffered ? .chatGPT : .gemini
    }
}

/// How the assistant's marks look. Thickness, text size and font show while the marks are still red; the colour is
/// what they turn when they are kept.
extension TutorSettings {
    static let keptColorKey = "tutor.marks.color"
    static let thicknessKey = "tutor.marks.thickness"
    static let textSizeKey = "tutor.marks.textSize"
    static let faceKey = "tutor.marks.face"

    enum Thickness: String, CaseIterable, Identifiable {
        case thin, medium, thick
        var id: String { rawValue }
        var points: CGFloat {
            switch self {
            case .thin: 1.5
            case .medium: 2.5
            case .thick: 4
            }
        }
        var title: String {
            switch self {
            case .thin: String(localized: "Thin")
            case .medium: String(localized: "Medium")
            case .thick: String(localized: "Thick")
            }
        }
    }

    /// The size of written answers when the assistant doesn't ask for one: its own handwriting's, or a fixed size.
    enum TextSize: String, CaseIterable, Identifiable {
        case handwriting, small, medium, large, extraLarge
        var id: String { rawValue }
        var points: CGFloat? {
            switch self {
            case .handwriting: nil
            case .small: 14
            case .medium: 18
            case .large: 24
            case .extraLarge: 32
            }
        }
        var title: String {
            switch self {
            case .handwriting: String(localized: "Match My Handwriting")
            case .small: String(localized: "Small")
            case .medium: String(localized: "Medium")
            case .large: String(localized: "Large")
            case .extraLarge: String(localized: "Extra Large")
            }
        }
    }

    static var keptColor: TextBox.Tint { UserDefaults.standard.string(forKey: keptColorKey).flatMap(TextBox.Tint.init) ?? .tomato }
    static var thickness: Thickness { UserDefaults.standard.string(forKey: thicknessKey).flatMap(Thickness.init) ?? .medium }
    static var textSize: TextSize { UserDefaults.standard.string(forKey: textSizeKey).flatMap(TextSize.init) ?? .handwriting }
    static var face: TextBox.Face { UserDefaults.standard.string(forKey: faceKey).flatMap(TextBox.Face.init) ?? .system }
}
