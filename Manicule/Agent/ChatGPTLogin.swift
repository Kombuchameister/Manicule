import AuthenticationServices
import CryptoKit
import Foundation
import Network
import Security
import UIKit

/// Signing in with a ChatGPT plan, so Think Harder can run on it instead of a Gemini key. The same OAuth sign-in Codex
/// uses: the user signs in to OpenAI in the system's sign-in sheet, OpenAI sends the browser back to
/// http://localhost:1455/auth/callback, and a listener in the app, which stays in front behind the sheet, takes the code.
/// The tokens stay in this iPad's keychain.
enum ChatGPTAuth {
    /// Whether this build offers signing in with a ChatGPT plan at all. Off unless the build defines CHATGPT_PLAN (see
    /// Config/Signing.local.xcconfig.example): the sign-in borrows the OAuth client of OpenAI's own coding tools, which
    /// OpenAI hasn't approved for this app, so release builds leave it out.
    #if CHATGPT_PLAN
    static let isOffered = true
    #else
    static let isOffered = false
    #endif

    static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"
    static let issuer = "https://auth.openai.com"
    static let port: UInt16 = 1455
    static let callbackPath = "/auth/callback"
    static let redirectURI = "http://localhost:1455/auth/callback"
    static let responsesEndpoint = "https://chatgpt.com/backend-api/codex/responses"
    static let modelsEndpoint = "https://chatgpt.com/backend-api/codex/models"
    /// The client version the model list is asked for; older versions are offered fewer models.
    static let clientVersion = "1.3.5"

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// What is kept of a sign-in.
    struct Tokens: Codable, Equatable, Sendable {
        var access: String
        var refresh: String
        var accountID: String?
        var plan: String?
        var expires: Date
    }

    // MARK: Pieces of the sign-in

    struct PKCE: Sendable {
        let verifier: String
        let challenge: String

        static func make() -> PKCE {
            let charset = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
            let verifier = String((0..<64).map { _ in charset.randomElement()! })
            return PKCE(verifier: verifier, challenge: base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))))
        }
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func randomState() -> String {
        base64URL(Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }))
    }

    static func authorizeURL(state: String, pkce: PKCE) -> URL {
        var components = URLComponents(string: "\(issuer)/oauth/authorize")!
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "scope", value: "openid profile email offline_access"),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "id_token_add_organizations", value: "true"),
            URLQueryItem(name: "codex_cli_simplified_flow", value: "true"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "originator", value: "opencode"),
        ]
        return components.url!
    }

    /// The code from the first line of the callback request, like "GET /auth/callback?code=…&state=… HTTP/1.1".
    static func code(fromRequestLine line: String, state: String) -> Result<String, Failure> {
        let parts = line.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, let components = URLComponents(string: "http://localhost\(parts[1])"),
              components.path == callbackPath else { return .failure(Failure(message: "OpenAI's sign-in came back in a form the app didn't expect.")) }
        let query = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        if let error = query["error"], !error.isEmpty {
            return .failure(Failure(message: query["error_description"].flatMap { $0.isEmpty ? nil : $0 } ?? error))
        }
        guard query["state"] == state else { return .failure(Failure(message: "The sign-in didn't match the one the app started.")) }
        guard let code = query["code"], !code.isEmpty else { return .failure(Failure(message: "OpenAI's sign-in sent no code.")) }
        return .success(code)
    }

    /// The claims in a JSON web token, without checking its signature: only the account and plan are read from it.
    static func claims(of token: String) -> JSONValue? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// The tokens from OpenAI's token answer, with the account and plan read from the ID token (or the access token).
    static func tokens(from response: JSONValue, keeping old: Tokens? = nil) -> Tokens? {
        guard let access = response["access_token"]?.stringValue else { return nil }
        let refresh = response["refresh_token"]?.stringValue ?? old?.refresh ?? ""
        let id = response["id_token"]?.stringValue.flatMap(claims(of:))
        let accessClaims = claims(of: access)
        let chosen = id ?? accessClaims
        let auth = chosen?["https://api.openai.com/auth"]
        let account = chosen?["chatgpt_account_id"]?.stringValue ?? auth?["chatgpt_account_id"]?.stringValue
            ?? chosen?["organizations"]?.arrayValue?.first?["id"]?.stringValue ?? old?.accountID
        let plan = chosen?["chatgpt_plan_type"]?.stringValue ?? auth?["chatgpt_plan_type"]?.stringValue ?? old?.plan
        let expires = accessClaims?["exp"]?.doubleValue.map(Date.init(timeIntervalSince1970:))
            ?? Date.now.addingTimeInterval(response["expires_in"]?.doubleValue ?? 3600)
        return Tokens(access: access, refresh: refresh, accountID: account, plan: plan, expires: expires)
    }

    // MARK: Keychain

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.manicule.tutor",
         kSecAttrAccount as String: "chatgpt-login"]
    }

    static var saved: Tokens? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(Tokens.self, from: data)
    }

    static func save(_ tokens: Tokens?) {
        SecItemDelete(query as CFDictionary)
        guard let tokens, let data = try? JSONEncoder().encode(tokens) else { return }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }

    // MARK: Tokens

    private static func tokenRequest(_ fields: [String: String]) async throws -> JSONValue {
        var request = URLRequest(url: URL(string: "\(issuer)/oauth/token")!, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        request.httpBody = Data(fields.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&").utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        let body = (try? JSONDecoder().decode(JSONValue.self, from: data)) ?? .null
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw Failure(message: body["error_description"]?.stringValue ?? body["error"]?.stringValue ?? "OpenAI's sign-in answered HTTP \(status).")
        }
        return body
    }

    static func exchange(code: String, pkce: PKCE) async throws -> Tokens {
        let body = try await tokenRequest(["grant_type": "authorization_code", "code": code, "redirect_uri": redirectURI,
                                           "client_id": clientID, "code_verifier": pkce.verifier])
        guard let tokens = tokens(from: body) else { throw Failure(message: "OpenAI's sign-in sent no token.") }
        return tokens
    }

    /// A current access token and the account it is for, refreshed and saved again when it is about to run out.
    static func current() async throws -> Tokens {
        guard let saved, !saved.access.isEmpty else { throw Failure(message: "Not signed in to ChatGPT.") }
        guard saved.expires.timeIntervalSinceNow < 120 else { return saved }
        guard !saved.refresh.isEmpty else { throw Failure(message: "The ChatGPT sign-in ran out; sign in again in Settings.") }
        let body = try await tokenRequest(["grant_type": "refresh_token", "refresh_token": saved.refresh, "client_id": clientID])
        guard let renewed = tokens(from: body, keeping: saved) else { throw Failure(message: "OpenAI sent no new token.") }
        save(renewed)
        return renewed
    }

    /// The headers that ask ChatGPT's backend as the signed-in account.
    static func headers() async throws -> [String: String] {
        let tokens = try await current()
        var headers = ["Authorization": "Bearer \(tokens.access)"]
        if let account = tokens.accountID, !account.isEmpty { headers["ChatGPT-Account-Id"] = account }
        return headers
    }
}

/// Runs one sign-in: the listener for OpenAI's redirect and the system's sign-in sheet.
@MainActor
final class ChatGPTSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private var listener: NWListener?
    private var waiting: CheckedContinuation<String, Error>?
    /// The window the sign-in sheet shows over, chosen before it starts.
    private var anchor: ASPresentationAnchor?

    func signIn() async throws -> ChatGPTAuth.Tokens {
        let state = ChatGPTAuth.randomState(), pkce = ChatGPTAuth.PKCE.make()
        defer { finish() }
        let code = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            waiting = continuation
            // The key window, or else a new one in the app's scene: a window made without a scene is deprecated on the Mac.
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            guard let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first.map({ UIWindow(windowScene: $0) }) else {
                return resume(.failure(ChatGPTAuth.Failure(message: "The sign-in sheet needs a window to open over.")))
            }
            anchor = window
            do {
                try listen(state: state)
            } catch {
                return resume(.failure(ChatGPTAuth.Failure(message: "The app couldn't listen for OpenAI's answer: \(error.localizedDescription)")))
            }
            // OpenAI sends the browser to localhost, which the listener answers; the sheet's own callback never comes,
            // so its scheme is one nothing uses.
            let session = ASWebAuthenticationSession(url: ChatGPTAuth.authorizeURL(state: state, pkce: pkce),
                                                     callbackURLScheme: "manicule-chatgpt") { [weak self] _, error in
                Task { @MainActor in
                    guard let self, self.waiting != nil else { return }
                    let cancelled = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
                    self.resume(.failure(ChatGPTAuth.Failure(message: cancelled ? "Sign-in cancelled." : error?.localizedDescription ?? "Sign-in ended.")))
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.session = session
            if !session.start() { resume(.failure(ChatGPTAuth.Failure(message: "The sign-in sheet couldn't open."))) }
        }
        let tokens = try await ChatGPTAuth.exchange(code: code, pkce: pkce)
        ChatGPTAuth.save(tokens)
        return tokens
    }

    private func listen(state: String) throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: ChatGPTAuth.port)!)
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .main)
            Self.read(connection, Data()) { line in
                let result = ChatGPTAuth.code(fromRequestLine: line, state: state)
                Self.reply(connection, signedIn: (try? result.get()) != nil)
                Task { @MainActor in self?.resume(result.mapError { $0 as Error }) }
            }
        }
        listener.stateUpdateHandler = { [weak self] update in
            if case .failed(let error) = update {
                Task { @MainActor in self?.resume(.failure(error)) }
            }
        }
        listener.start(queue: .main)
        self.listener = listener
    }

    nonisolated private static func read(_ connection: NWConnection, _ buffer: Data, then: @escaping @Sendable (String) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { content, _, done, error in
            var buffer = buffer
            if let content { buffer.append(content) }
            if let text = String(data: buffer, encoding: .utf8), let end = text.range(of: "\r\n") {
                return then(String(text[..<end.lowerBound]))
            }
            if done || error != nil { return then("") }
            read(connection, buffer, then: then)
        }
    }

    nonisolated private static func reply(_ connection: NWConnection, signedIn: Bool) {
        let page = signedIn ? "Signed in to ChatGPT. You can close this and go back to Notes." : "The sign-in didn't work. Close this and try again in Notes."
        let body = Data("<!doctype html><meta name=viewport content='width=device-width'><body style='font:20px -apple-system;padding:40px'>\(page)".utf8)
        var data = Data("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        data.append(body)
        connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
    }

    private func resume(_ result: Result<String, Error>) {
        guard let waiting else { return }
        self.waiting = nil
        waiting.resume(with: result)
    }

    private func finish() {
        listener?.cancel()
        listener = nil
        session?.cancel()
        session = nil
        anchor = nil
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        guard let anchor else { preconditionFailure("signIn() chooses the window before the sheet starts") }
        return anchor
    }
}
