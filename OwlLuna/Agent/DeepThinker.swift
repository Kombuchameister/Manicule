import Foundation

/// Think Harder. Gemini's live model stops calling its tools once it is set to think, so the live connection stays quick
/// and hands a hard question to a stronger Gemini model that thinks at length; what comes back is what the live model
/// writes on the page or shows in the panel.
struct DeepThinker: Sendable {
    let apiKey: String

    static let base = "https://generativelanguage.googleapis.com/v1beta/"
    /// The model chosen last time, and when, so the list of models is read about once a day.
    static let chosenKey = "tutor.thinker.model"
    static let chosenAtKey = "tutor.thinker.chosenAt"
    /// Used when the list of models can't be read.
    static let fallbackModel = "models/gemini-pro-latest"

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// What the thinking model is told about its job.
    static let brief = """
    You answer questions for a live voice assistant that works beside a physicist's handwritten notes on an iPad. Think the \
    question through carefully and answer it completely and correctly: give the derivation, proof or calculation with its \
    steps, and the result last. Use TeX between dollar signs for maths, $$…$$ for displayed equations, one step per line. Be \
    concise: no preamble, no restating the question, no offers of further help. Pictures of the user's handwritten pages \
    may come with the question, each with a grey strip across the top naming its page; the question says which they are.
    """

    // MARK: Choosing the model

    /// The strongest model for thinking among those the key may use: the newest Gemini version, Pro before Flash, a
    /// stable release before a preview, and nothing made for live audio, speech, pictures or embeddings.
    static func choose(from models: [JSONValue]) -> String? {
        let unwanted = ["live", "tts", "audio", "image", "embed", "aqa", "lite", "robotics", "computer", "nano", "learnlm", "gemma"]
        func version(_ name: String) -> Double {
            let rest = name.split(separator: "gemini-").last.map(String.init) ?? ""
            return Double(rest.prefix { $0.isNumber || $0 == "." }) ?? 0
        }
        let usable = models.compactMap { model -> String? in
            guard let name = model["name"]?.stringValue, name.hasPrefix("models/gemini-"),
                  model["supportedGenerationMethods"]?.arrayValue?.contains(.string("generateContent")) == true,
                  !unwanted.contains(where: { name.contains($0) }) else { return nil }
            return name
        }
        func rank(_ name: String) -> (Double, Int, Int, Int) {
            let tier = name.contains("-pro") ? 2 : name.contains("-flash") ? 1 : 0
            let stable = name.contains("preview") || name.contains("exp") ? 0 : 1
            // "gemini-pro-latest" names no version but follows the newest Pro.
            let latest = name.hasSuffix("-latest") ? 1 : 0
            return (version(name), tier, stable, latest)
        }
        return usable.max { rank($0) < rank($1) }
    }

    /// The model to ask, read from the list of models the key may use and kept for a day.
    func model() async -> String {
        let defaults = UserDefaults.standard
        if let chosen = defaults.string(forKey: Self.chosenKey),
           let at = defaults.object(forKey: Self.chosenAtKey) as? Date, Date.now.timeIntervalSince(at) < 86_400 {
            return chosen
        }
        var models: [JSONValue] = []
        var page: String?
        repeat {
            var components = URLComponents(string: Self.base + "models")!
            components.queryItems = [URLQueryItem(name: "pageSize", value: "200")] + (page.map { [URLQueryItem(name: "pageToken", value: $0)] } ?? [])
            guard let url = components.url, let body = try? await get(url) else { break }
            models += body["models"]?.arrayValue ?? []
            page = body["nextPageToken"]?.stringValue
        } while page?.isEmpty == false
        guard let chosen = Self.choose(from: models) else { return Self.fallbackModel }
        defaults.set(chosen, forKey: Self.chosenKey)
        defaults.set(Date.now, forKey: Self.chosenAtKey)
        return chosen
    }

    // MARK: Asking

    /// The request for one question: the brief, the question with what the live model knows of the conversation, the
    /// pictures of the notes (`seen` says which they are), and as much thinking as the model allows.
    static func request(question: String, context: String, pictures: [Data], seen: String = "", thinks: Bool = true) -> JSONValue {
        var parts: [JSONValue] = pictures.map {
            .object(["inlineData": .object(["mimeType": .string("image/jpeg"), "data": .string($0.base64EncodedString())])])
        }
        var asked = question
        if !context.isEmpty { asked += "\n\nWhat the conversation so far makes relevant:\n\(context)" }
        if !pictures.isEmpty, !seen.isEmpty { asked += "\n\n\(seen)" }
        parts.append(.object(["text": .string(asked)]))
        var generation: [String: JSONValue] = [:]
        if thinks { generation["thinkingConfig"] = .object(["thinkingLevel": .string("HIGH")]) }
        return .object([
            "systemInstruction": .object(["parts": .array([.object(["text": .string(brief)])])]),
            "contents": .array([.object(["role": .string("user"), "parts": .array(parts)])]),
            "generationConfig": .object(generation),
        ])
    }

    /// The answer's text, leaving out any thought summaries.
    static func text(of response: JSONValue) -> String? {
        let parts = response["candidates"]?.arrayValue?.first?["content"]?["parts"]?.arrayValue ?? []
        let text = parts.compactMap { part -> String? in
            guard part["thought"]?.boolValue != true else { return nil }
            return part["text"]?.stringValue
        }.joined()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Asks the thinking model. A model that won't take the thinking setting is asked again without it.
    func answer(question: String, context: String, pictures: [Data], seen: String) async throws -> (text: String, model: String) {
        let model = await model()
        guard let url = URL(string: Self.base + model + ":generateContent") else { throw Failure(message: "Bad model name \(model)") }
        do {
            let reply = try await post(url, Self.request(question: question, context: context, pictures: pictures, seen: seen))
            guard let text = Self.text(of: reply) else { throw Failure(message: "\(model) gave no answer.") }
            return (text, model)
        } catch let failure as Failure where failure.message.localizedCaseInsensitiveContains("thinking") {
            let reply = try await post(url, Self.request(question: question, context: context, pictures: pictures, seen: seen, thinks: false))
            guard let text = Self.text(of: reply) else { throw Failure(message: "\(model) gave no answer.") }
            return (text, model)
        }
    }

    private func get(_ url: URL) async throws -> JSONValue {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        return try await send(request)
    }

    private func post(_ url: URL, _ body: JSONValue) async throws -> JSONValue {
        // Thinking hard on a long derivation can take a couple of minutes.
        var request = URLRequest(url: url, timeoutInterval: 240)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return try await send(request)
    }

    private func send(_ request: URLRequest) async throws -> JSONValue {
        let (data, response) = try await URLSession.shared.data(for: request)
        let body = (try? JSONDecoder().decode(JSONValue.self, from: data)) ?? .null
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw Failure(message: body["error"]?["message"]?.stringValue ?? "HTTP \(status)")
        }
        return body
    }
}
