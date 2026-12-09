import Foundation
import Security

/// A Wolfram Engine on another machine, reached over the network (on the user's Mac, over Tailscale), that the
/// assistant sends Wolfram Language to. Set up in Settings › Assistant: the host's address and the token it printed.
/// The host itself is `WolframHost/` in the repository: it runs each piece of code on its own, in a sandbox, and answers
/// with the result as TeX.
enum WolframHost {
    static let addressKey = "wolfram.address"

    /// The address as set, like `http://100.101.208.102:8765`; nil while none is set.
    static var address: URL? {
        guard let text = UserDefaults.standard.string(forKey: addressKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return URL(string: text.contains("://") ? text : "http://" + text)
    }

    static var isSetUp: Bool { address != nil && WolframToken.read() != nil }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// What one run gave: the result as TeX and as Wolfram Language, and any messages the kernel printed on the way.
    struct Result: Equatable, Sendable {
        var tex: String
        var text: String
        var messages: [String]
        var seconds: Double
    }

    /// Whether the host answers with this token, within a few seconds.
    static func isAvailable() async -> Bool { await problem() == nil }

    /// Why the host can't be used, or nil when it answers with this token.
    static func problem() async -> String? {
        guard let request = request("health", timeout: 4) else {
            return String(localized: "Set the host's address and token in Settings › Assistant › Wolfram.")
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let answer = try? JSONValue.parse(data)
            if status == 200, answer?["ok"]?.boolValue == true { return nil }
            return answer?["error"]?.stringValue ?? String(localized: "The host answered with status \(status).")
        } catch {
            return error.localizedDescription
        }
    }

    /// Runs the code on the host. Throws with the host's own explanation when the code fails there: it doesn't parse,
    /// takes too long, or uses something the host doesn't allow.
    static func run(_ code: String) async throws -> Result {
        guard var request = request("run", timeout: 45) else {
            throw Failure(message: String(localized: "No Wolfram host is set up in Settings › Assistant."))
        }
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(JSONValue.object(["code": .string(code)]))
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return try parse(data, status: status)
    }

    /// The host's answer read: a result, or the error it gives.
    static func parse(_ data: Data, status: Int) throws -> Result {
        guard let answer = try? JSONValue.parse(data) else {
            throw Failure(message: String(localized: "The Wolfram host gave an answer that couldn't be read (status \(status))."))
        }
        let messages = answer["messages"]?.arrayValue?.compactMap(\.stringValue) ?? []
        guard status == 200, answer["ok"]?.boolValue == true else {
            let error = answer["error"]?.stringValue ?? String(localized: "The Wolfram host refused (status \(status)).")
            throw Failure(message: ([error] + messages).joined(separator: " "))
        }
        return Result(tex: answer["tex"]?.stringValue ?? "", text: answer["text"]?.stringValue ?? "", messages: messages,
                      seconds: answer["seconds"]?.doubleValue ?? 0)
    }

    private static func request(_ path: String, timeout: TimeInterval) -> URLRequest? {
        guard let address, let token = WolframToken.read() else { return nil }
        var request = URLRequest(url: address.appending(path: path), timeoutInterval: timeout)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }
}

/// The token the Wolfram host printed, kept in this device's keychain.
enum WolframToken {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.manicule.wolfram",
         kSecAttrAccount as String: "host-token"]
    }

    static func read() -> String? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
              let token = String(data: data, encoding: .utf8), !token.isEmpty else { return nil }
        return token
    }

    @discardableResult
    static func save(_ token: String) -> Bool {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        SecItemDelete(query as CFDictionary)
        guard !trimmed.isEmpty else { return true }
        var item = query
        item[kSecValueData as String] = Data(trimmed.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}
