import Foundation
import Security

/// The Gemini API key, kept in this device's keychain. It never leaves the device except to Google's API.
enum TutorKey {
    private static let service = "com.owlluna.tutor"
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

/// The tutor's choices in Settings.
enum TutorSettings {
    static let voiceKey = "tutor.voice"
    static let thinksKey = "tutor.thinksHarder"
    static let voices = ["Puck", "Kore", "Charon", "Aoede", "Fenrir", "Leda", "Orus", "Zephyr"]
    static let defaultVoice = "Puck"
    static let model = "models/gemini-4-live"

    static var voice: String { UserDefaults.standard.string(forKey: voiceKey) ?? defaultVoice }
    static var thinksHarder: Bool { UserDefaults.standard.bool(forKey: thinksKey) }
}
