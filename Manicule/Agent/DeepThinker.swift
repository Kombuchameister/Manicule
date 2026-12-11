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
    /// Tried first: the model the user picked for thinking. If the key can't use it, the strongest in the key's list is.
    static let preferredModel = "models/gemini-4-hydrogen"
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
    steps, and the result last. Your answer goes onto the user's page or into a panel exactly as you write it, so lay it \
    out to read like good notes: a short title on its own line, short paragraphs separated by a blank line, each key \
    equation displayed on its own line as $$…$$, inline maths as $…$, steps numbered "1.", "2.". Plain text only, no Markdown: \
    no #, no **, no tables. Be concise: no preamble, no restating the question, no offers of further help. Pictures of the user's handwritten pages \
    may come with the question, each with a grey strip across the top naming its page; the question says which they are.
    """

    /// What the thinking model is told when the live model hands it a Wolfram request: it reads the page itself and
    /// writes the code, so the live voice model never does.
    static let wolframBrief = """
    You write Wolfram Language for a physicist working in handwritten notes on an iPad. You get what they asked to have \
    computed, as their voice assistant relays it, and a picture of the page they are looking at, with a grey strip across \
    its top. Read the handwriting exactly as written: limits, indices, signs, factors and constants.

    Answer with one JSON object and nothing else: {"code": "…", "lhs": "…", "finishes_line": false, "x": 0, "y": 0, "assumptions": [{"label": "…", "wolfram": "…"}]}, or for \
    a graph {"code": "…", "labels": ["…"]}
    - code: Wolfram Language that stands alone and ends in the expression whose value is the answer: a formula or value, or, \
    when a graph or plot is asked for, the plot. Name symbols as the user writes them, so the result reads like their notes: a Greek letter as the \
    letter itself, such as \\[CapitalLambda] or \\[Lambda], and a subscripted symbol as Subscript[k, "E"], its label in \
    quotes. Active page/notebook assumptions listed in the prompt are already in $Assumptions (keep their exact symbol names). \
    Do not invent or inject unstated Assumptions -> ... into code unless the user explicitly wrote or asked for those conditions \
    (or a previous attempt returned unevaluated without them): let Wolfram evaluate under $Assumptions alone so it returns a \
    ConditionalExpression whenever an answer depends on unstated domain conditions, and the app displays them to the user.
    - assumptions: optional list of any extra domain assumptions your code explicitly assumes (beyond those already listed as active), \
    each with "label" (TeX without $, like "m > 0" or "n \\\\in \\\\mathbb{Z}") and "wolfram" (WL predicate, like "m > 0" or "Element[n, Integers]"). Leave empty whenever Wolfram can return a ConditionalExpression instead.
    - A plot: end the code in one plot, never a row, grid or list of them. A 2D plot of curves and points alone (Plot, ParametricPlot, PolarPlot, \
    ContourPlot of equations written with ==, ListPlot, ListLinePlot) is redrawn by the app in its own style from its \
    lines and points, as a graph; any other 2D plot (ContourPlot or DensityPlot of a function, RegionPlot, VectorPlot, \
    StreamPlot, ComplexPlot, Filling) is kept as Wolfram draws it. For a differential equation, plot its NDSolveValue \
    solution. Curves are told apart by their colour: plot several in one call, as a list, and colour them with the \
    app's colours in turn, PlotStyle -> {\(WolframHost.paletteForCode)}, which it shows in dark mode too. Choose ranges \
    that show what matters. Leave out legends and plot labels; label axes only when what they measure isn't plain. A 3D \
    plot (Plot3D, ParametricPlot3D, ContourPlot3D, RegionPlot3D, SphericalPlot3D, VectorPlot3D, ListPointPlot3D, or \
    Graphics3D of spheres, cylinders, cones, cuboids, tubes, arrows, lines and points) becomes a model the user turns on \
    the page: the app draws its box, ticks and axis labels in its own ink and lights it, so keep the default Boxed and \
    Axes, and colour its surfaces and curves with the app's colours as above. Text inside it isn't shown, and parts moved \
    with Rotate, Translate or GeometricTransformation can't be: give coordinates directly. Wolfram's default PlotPoints \
    are enough; keep a model under 300000 triangles.
    - labels: with a plot, each curve's name for the graph's key, in the order the code plots them, as plain text with \
    Unicode symbols, such as "x² + y³ = 1", "r = 1 + cos θ" or "θ(t)".
    - lhs: what the code computes, in TeX without dollar signs or an equals sign, as the user wrote it.
    - finishes_line: true when the result completes a line on the page that ends in an equals sign and the request doesn't \
    ask for it elsewhere; the result then goes right after that sign, and only the result is shown.
    - x, y: with finishes_line, the middle of that equals sign, from 0 to 1000 across the width and down the height of the \
    picture, strip included, from its top left corner.
    If the request or the writing it means is too unclear to compute, answer {"problem": "what is unclear"} instead of guessing.
    """

    /// What the thinking model answered to a Wolfram request.
    struct WolframPlan: Equatable {
        var code: String
        var lhs: String?
        var finishesLine = false
        var x: Double?
        var y: Double?
        /// For a plot, its curves' names, in the order plotted.
        var labels: [String] = []
        /// Any new domain assumptions introduced beyond the active page/notebook list.
        var assumptions: [MathAssumption] = []
    }

    enum WolframAnswer: Equatable {
        case plan(WolframPlan)
        /// It couldn't tell what to compute, and says why.
        case problem(String)
    }

    /// The JSON object in a Wolfram answer, fenced or not; nil when there is none or it has neither code nor a problem.
    static func wolframAnswer(in text: String) -> WolframAnswer? {
        guard let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"), open < close,
              let object = try? JSONValue.parse(Data(text[open...close].utf8)) else { return nil }
        if let problem = object["problem"]?.stringValue, !problem.isEmpty { return .problem(problem) }
        guard let code = object["code"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty else { return nil }
        let lhs = object["lhs"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let labels = object["labels"]?.arrayValue?.compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) } ?? []
        let assumptions = MathAssumptions.merged(object["assumptions"]?.arrayValue?.compactMap(MathAssumption.init(json:)) ?? [])
        return .plan(WolframPlan(code: code, lhs: lhs?.isEmpty == false ? lhs : nil, finishesLine: object["finishes_line"]?.boolValue == true,
                                 x: object["x"]?.doubleValue, y: object["y"]?.doubleValue, labels: labels, assumptions: assumptions))
    }

    // MARK: Choosing the model

    /// The strongest model for thinking among those the key may use: the newest Gemini version, Pro before Flash, a
    /// stable release before a preview, and nothing made for live audio, speech, pictures or embeddings.
    static func choose(from models: [JSONValue]) -> String? { ranked(models).first }

    /// The usable models, strongest first.
    static func ranked(_ models: [JSONValue]) -> [String] {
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
        return usable.sorted { rank($0) > rank($1) }
    }

    /// The model an error says to use instead, as in "…no longer available to new users. Please update your code to
    /// use models/gemini-4-carbon…".
    static func suggested(in message: String) -> String? {
        guard let use = message.range(of: "use "),
              let range = message.range(of: #"models/[A-Za-z0-9._-]*[A-Za-z0-9]"#, options: .regularExpression,
                                        range: use.upperBound..<message.endIndex) else { return nil }
        return String(message[range])
    }

    /// Whether an error means this model can't be used, so another should be tried.
    static func isGone(_ message: String) -> Bool {
        ["no longer available", "not found", "is not supported", "deprecated", "has been shut down", "not available",
         "permission", "does not have access"]
            .contains { message.localizedCaseInsensitiveContains($0) }
    }

    /// The models to try: the one that last worked, if that was under a day ago; else the preferred model, then the key's
    /// list, strongest first.
    func candidates() async -> [String] {
        let defaults = UserDefaults.standard
        if let chosen = defaults.string(forKey: Self.chosenKey),
           let at = defaults.object(forKey: Self.chosenAtKey) as? Date, Date.now.timeIntervalSince(at) < 86_400 {
            return [chosen]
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
        let ranked = Self.ranked(models)
        return [Self.preferredModel] + (ranked.isEmpty ? [Self.fallbackModel] : ranked)
    }

    private func remember(_ model: String?) {
        UserDefaults.standard.set(model, forKey: Self.chosenKey)
        UserDefaults.standard.set(model == nil ? nil : Date.now, forKey: Self.chosenAtKey)
    }

    // MARK: Asking

    /// The request for one question: the brief, the question with what the live model knows of the conversation, the
    /// pictures of the notes (`seen` says which they are), and as much thinking as the model allows.
    static func request(question: String, context: String, pictures: [Data], seen: String = "", brief: String = Self.brief, thinks: Bool = true, thinkingLevel: String? = nil) -> JSONValue {
        var parts: [JSONValue] = pictures.map {
            .object(["inlineData": .object(["mimeType": .string("image/jpeg"), "data": .string($0.base64EncodedString())])])
        }
        var asked = question
        if !context.isEmpty { asked += "\n\nWhat the conversation so far makes relevant:\n\(context)" }
        if !pictures.isEmpty, !seen.isEmpty { asked += "\n\n\(seen)" }
        parts.append(.object(["text": .string(asked)]))
        var generation: [String: JSONValue] = [:]
        if thinks { generation["thinkingConfig"] = .object(["thinkingLevel": .string(thinkingLevel ?? "HIGH")]) }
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

    /// Asks the strongest model that answers. A model Google has retired is passed over for the one its error names,
    /// or the next in the list; the one that answers is remembered for a day.
    func answer(question: String, context: String, pictures: [Data], seen: String, brief: String = Self.brief) async throws -> (text: String, model: String) {
        var queue = await candidates(), tried: Set<String> = [], cached = queue.count == 1
        var lastFailure: Error = Failure(message: "No Gemini model to think with.")
        while let model = queue.first, tried.count < 5 {
            queue.removeFirst()
            guard tried.insert(model).inserted else { continue }
            do {
                let answer = try await ask(model, question: question, context: context, pictures: pictures, seen: seen, brief: brief)
                remember(model)
                return answer
            } catch let failure as Failure where Self.isGone(failure.message) {
                await TutorLog.write("\(model) can't be used: \(failure.message.prefix(160))")
                lastFailure = failure
                remember(nil)
                if let next = Self.suggested(in: failure.message) { queue.insert(next, at: 0) }
                if cached {
                    // The remembered model went away: read the list again.
                    cached = false
                    queue += await candidates()
                }
            }
        }
        throw lastFailure
    }

    /// Asks one model. A model that won't take the thinking setting is asked again without it.
    private func ask(_ model: String, question: String, context: String, pictures: [Data], seen: String, brief: String) async throws -> (text: String, model: String) {
        let res = try await askWithUsage(model, question: question, context: context, pictures: pictures, seen: seen, brief: brief)
        return (res.text, res.model)
    }

    /// Asks a specific Gemini model (bare ID or `models/...`), falling back without thinking if rejected.
    func answer(model: String, question: String, context: String, pictures: [Data], seen: String,
                brief: String = Self.brief, thinkingLevel: GeminiThinkingLevel = .high) async throws -> (text: String, model: String, inputTokens: Int?, outputTokens: Int?) {
        let clean = AIModelCatalog.normalizeGeminiID(model)
        guard !clean.isEmpty else {
            let res = try await answer(question: question, context: context, pictures: pictures, seen: seen, brief: brief)
            return (res.text, res.model, nil, nil)
        }
        return try await askWithUsage("models/\(clean)", question: question, context: context, pictures: pictures, seen: seen, brief: brief, thinkingLevel: thinkingLevel)
    }

    private func askWithUsage(_ model: String, question: String, context: String, pictures: [Data], seen: String,
                              brief: String, thinkingLevel: GeminiThinkingLevel = .high) async throws -> (text: String, model: String, inputTokens: Int?, outputTokens: Int?) {
        guard let url = URL(string: Self.base + model + ":generateContent") else { throw Failure(message: "Bad model name \(model)") }
        let apiLevel = thinkingLevel.apiLevel
        let reply: JSONValue
        do {
            reply = try await post(url, Self.request(question: question, context: context, pictures: pictures, seen: seen, brief: brief,
                                                     thinks: apiLevel != nil, thinkingLevel: apiLevel))
        } catch let failure as Failure where apiLevel != nil && failure.message.localizedCaseInsensitiveContains("thinking") {
            reply = try await post(url, Self.request(question: question, context: context, pictures: pictures, seen: seen, brief: brief, thinks: false))
        }
        guard let text = Self.text(of: reply) else { throw Failure(message: "\(model) gave no answer.") }
        let resolved = reply["modelVersion"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? model
        let usage = reply["usageMetadata"]
        return (text, resolved, usage?["promptTokenCount"]?.intValue, usage?["candidatesTokenCount"]?.intValue)
    }

    // MARK: On a ChatGPT plan

    /// The request for one question on a ChatGPT plan, in the Responses form Codex uses, for the pinned model and effort.
    static func chatGPTRequest(_ pin: ChatGPTPin = .thinkHarder, question: String, context: String, pictures: [Data], seen: String, brief: String = Self.brief) -> JSONValue {
        var asked = question
        if !context.isEmpty { asked += "\n\nWhat the conversation so far makes relevant:\n\(context)" }
        if !pictures.isEmpty, !seen.isEmpty { asked += "\n\n\(seen)" }
        let content: [JSONValue] = pictures.map {
            .object(["type": .string("input_image"), "image_url": .string("data:image/jpeg;base64,\($0.base64EncodedString())")])
        } + [.object(["type": .string("input_text"), "text": .string(asked)])]
        return .object([
            "model": .string(pin.model),
            "instructions": .string(brief),
            "input": .array([.object(["role": .string("user"), "content": .array(content)])]),
            "reasoning": .object(["effort": .string(pin.effort)]),
            "store": .bool(false),
            "stream": .bool(true),
        ])
    }

    /// The answer's text from Codex's event stream.
    static func chatGPTText(ofStream stream: String) -> String? {
        var deltas = "", done: [String] = []
        for line in stream.split(whereSeparator: \.isNewline) where line.hasPrefix("data: ") {
            guard let data = line.dropFirst(6).data(using: .utf8), let event = try? JSONDecoder().decode(JSONValue.self, from: data) else { continue }
            switch event["type"]?.stringValue {
            case "response.output_text.delta": deltas += event["delta"]?.stringValue ?? ""
            case "response.output_text.done": if let text = event["text"]?.stringValue { done.append(text) }
            default: break
            }
        }
        let text = (deltas.isEmpty ? done.joined(separator: "\n") : deltas).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// The model that answered and the reasoning effort it was given, as Codex's event stream reports them when the
    /// response is created and completed.
    static func chatGPTModel(ofStream stream: String) -> (model: String?, effort: String?) {
        var model: String?, effort: String?
        for line in stream.split(whereSeparator: \.isNewline) where line.hasPrefix("data: ") {
            guard let data = line.dropFirst(6).data(using: .utf8), let event = try? JSONDecoder().decode(JSONValue.self, from: data),
                  let response = event["response"] else { continue }
            if let named = response["model"]?.stringValue, !named.isEmpty { model = named }
            if let level = response["reasoning"]?["effort"]?.stringValue, !level.isEmpty { effort = level }
        }
        return (model, effort)
    }

    /// Token counts reported in Codex's stream, when present.
    static func chatGPTUsage(ofStream stream: String) -> (inputTokens: Int?, outputTokens: Int?) {
        var input: Int?, output: Int?
        for line in stream.split(whereSeparator: \.isNewline) where line.hasPrefix("data: ") {
            guard let data = line.dropFirst(6).data(using: .utf8), let event = try? JSONDecoder().decode(JSONValue.self, from: data),
                  let usage = event["response"]?["usage"] else { continue }
            if let i = usage["input_tokens"]?.intValue { input = i }
            if let o = usage["output_tokens"]?.intValue { output = o }
        }
        return (input, output)
    }

    /// Asks the model pinned for `use`, at its effort, once Codex's list shows the plan has it.
    static func answerWithChatGPT(pin: ChatGPTPin = .thinkHarder, feature: String = AIUse.thinkHarder.title,
                                  question: String, context: String, pictures: [Data], seen: String,
                                  brief: String = Self.brief) async throws -> (text: String, model: String) {
        let started = Date.now
        do {
            let headers = try await ChatGPTAuth.headers()
            try await pin.check(headers: headers)

            var request = URLRequest(url: URL(string: ChatGPTAuth.responsesEndpoint)!, timeoutInterval: 240)
            request.httpMethod = "POST"
            for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            request.httpBody = try JSONEncoder().encode(chatGPTRequest(pin, question: question, context: context, pictures: pictures, seen: seen, brief: brief))
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw Failure(message: pin.refusal(AIClient.problem(in: data, status: 0), status: status)) }
            let stream = String(decoding: data, as: UTF8.self)
            guard let text = chatGPTText(ofStream: stream) else { throw Failure(message: "\(pin.model) gave no answer.") }
            let said = chatGPTModel(ofStream: stream)
            let usage = chatGPTUsage(ofStream: stream)
            let resolvedModel = said.model ?? pin.model
            let resolvedEffort = said.effort ?? pin.effort
            AIUsageLog.log(AIUsageEntry(
                feature: feature,
                provider: AIProvider.chatGPT.title,
                model: resolvedModel,
                durationSeconds: Date.now.timeIntervalSince(started),
                inputTokens: usage.inputTokens,
                outputTokens: usage.outputTokens,
                outcome: .succeeded
            ))
            return (text, "\(AIProvider.chatGPT.title) · \(resolvedModel), \(resolvedEffort) reasoning")
        } catch {
            AIUsageLog.log(AIUsageEntry(
                feature: feature,
                provider: AIProvider.chatGPT.title,
                model: pin.model,
                durationSeconds: Date.now.timeIntervalSince(started),
                outcome: .failed,
                error: error.localizedDescription
            ))
            throw error
        }
    }

    /// Asks whichever thinking model is configured in Settings › AI Models, usable outside a voice session.
    @MainActor
    static func ask(question: String, context: String = "", pictures: [Data] = [], seen: String = "",
                    brief: String = Self.brief) async throws -> (text: String, model: String) {
        let provider = AISettings.provider(for: .thinkHarder)
        let model = AISettings.model(for: .thinkHarder, provider: provider)
        switch provider {
        case .chatGPT:
            return try await answerWithChatGPT(pin: .thinkHarder, feature: AIUse.thinkHarder.title,
                                               question: question, context: context, pictures: pictures, seen: seen, brief: brief)
        case .gemini:
            guard let key = TutorKey.read() else {
                throw Failure(message: String(localized: "Add a Gemini API key in Settings › AI Providers."))
            }
            let started = Date.now
            let level = AISettings.geminiThinkingLevel(for: .thinkHarder)
            do {
                let res = try await DeepThinker(apiKey: key).answer(
                    model: model, question: question, context: context, pictures: pictures, seen: seen, brief: brief, thinkingLevel: level
                )
                let cleanModel = AIModelCatalog.normalizeGeminiID(res.model)
                AIUsageLog.log(AIUsageEntry(
                    feature: AIUse.thinkHarder.title,
                    provider: AIProvider.gemini.title,
                    model: cleanModel,
                    durationSeconds: Date.now.timeIntervalSince(started),
                    inputTokens: res.inputTokens,
                    outputTokens: res.outputTokens,
                    outcome: .succeeded
                ))
                return (res.text, AIClient.label(.gemini, model: cleanModel))
            } catch {
                AIUsageLog.log(AIUsageEntry(
                    feature: AIUse.thinkHarder.title,
                    provider: AIProvider.gemini.title,
                    model: AIModelCatalog.normalizeGeminiID(model),
                    durationSeconds: Date.now.timeIntervalSince(started),
                    outcome: .failed,
                    error: error.localizedDescription
                ))
                throw error
            }
        case .openAI, .anthropic, .custom:
            return try await answerWithProvider(provider, model: model, use: .thinkHarder,
                                                question: question, context: context, pictures: pictures, seen: seen, brief: brief)
        case .onDevice:
            throw Failure(message: String(localized: "Choose a cloud AI provider for Think Harder in Settings › AI Models."))
        }
    }

    /// Asks the model chosen under Settings › AI Models › Wolfram Tasks.
    @MainActor
    static func askForWolfram(question: String, context: String = "", pictures: [Data] = [], seen: String = "",
                              brief: String = Self.wolframBrief) async throws -> (text: String, model: String) {
        let provider = AISettings.provider(for: .wolfram)
        let model = AISettings.model(for: .wolfram, provider: provider)
        switch provider {
        case .chatGPT:
            return try await answerWithChatGPT(pin: .wolfram, feature: AIUse.wolfram.title,
                                               question: question, context: context, pictures: pictures, seen: seen, brief: brief)
        case .gemini, .openAI, .anthropic, .custom:
            return try await answerWithProvider(provider, model: model, use: .wolfram,
                                                question: question, context: context, pictures: pictures, seen: seen, brief: brief)
        case .onDevice:
            throw Failure(message: String(localized: "Choose a cloud AI provider for Wolfram Tasks in Settings › AI Models."))
        }
    }

    /// Asks a specific `AIProvider` using `AIClient`.
    static func answerWithProvider(_ provider: AIProvider, model: String? = nil, use: AIUse = .notes,
                                   question: String, context: String, pictures: [Data], seen: String,
                                   brief: String = Self.brief) async throws -> (text: String, model: String) {
        let client = AIClient(provider, model: model, use: use)
        var asked = question
        if !context.isEmpty { asked += "\n\nWhat the conversation so far makes relevant:\n\(context)" }
        if !pictures.isEmpty, !seen.isEmpty, client.provider.seesPictures { asked += "\n\n\(seen)" }
        let shown = client.provider.seesPictures ? pictures : []
        let reply = try await client.answer(system: brief, messages: [AIMessage(role: .user, text: asked, pictures: shown)], maxTokens: 16_000)
        return (reply.text, AIClient.label(provider, model: reply.model))
    }

    /// Asks the model chosen for chatting in Settings › AI Models.
    static func answerWithChatModel(question: String, context: String, pictures: [Data], seen: String, brief: String = Self.brief) async throws -> (text: String, model: String) {
        let provider = AISettings.provider(for: .notes)
        return try await answerWithProvider(provider, model: AISettings.model(for: .notes, provider: provider), use: .notes,
                                            question: question, context: context, pictures: pictures, seen: seen, brief: brief)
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
