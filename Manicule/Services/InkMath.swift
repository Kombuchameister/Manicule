import UIKit
import PencilKit

/// Reads handwritten maths as TeX, with a model that sees pictures: the ink is drawn dark on white and sent to the
/// provider chosen in Settings › AI Models. The model also lists any functions of x it saw, for plotting.
enum InkMath {
    struct Reading: Sendable, Equatable {
        var latex: String
        var functions: [String]
        var model: String
    }

    static let instructions = """
    You read handwritten mathematics from pictures and write it as LaTeX. Reply with only a JSON object, no other text:
    {"latex": "...", "functions": ["..."]}
    "latex": everything written, in LaTeX without dollar signs, one written line per line (separate lines with a newline). \
    Keep the writer's own notation and order; don't solve, simplify or correct anything. Use \\frac, \\sqrt, ^{}, _{}, \
    \\int, \\sum, \\lim, \\cdot and the like as a typesetter would.
    "functions": every function of x in the writing that can be plotted, such as f(x) = x^2 - 4 or y = 2x + 1, each in \
    calculator form with ^ for powers and sqrt(), abs(), ln(), log(), exp(), sin(), cos(), tan() and pi; keep its name if \
    it has one ("g(x) = x - 2"), else give just the right-hand side. An empty list when there are none.
    If the pictures hold no maths, "latex" is the words written, and "functions" is empty.
    """

    /// The pictures of the ink, one for each page it is on, as JPEG.
    static func pictures(of pieces: [PKDrawing]) -> [Data] {
        pieces.compactMap { InkText.image(of: $0)?.jpegData(compressionQuality: 0.85) }
    }

    static func read(_ pieces: [PKDrawing]) async throws -> Reading {
        #if DEBUG
        if let scripted = LaunchOptions.value("-scriptedInkMath") {
            return Reading(latex: scripted, functions: MathExpression.functions(in: scripted), model: "Scripted")
        }
        #endif
        let providers = AISettings.mathProviders
        guard !providers.isEmpty else {
            throw AIFailure(message: String(localized: "Reading maths needs a model that sees pictures. Add a Gemini, OpenAI or Anthropic key, or sign in to ChatGPT, in Settings."))
        }
        let shots = await Task.detached(priority: .userInitiated) { Self.pictures(of: pieces) }.value
        guard !shots.isEmpty else { throw AIFailure(message: String(localized: "There's no ink to read.")) }
        let note = shots.count > 1 ? "The \(shots.count) pictures are parts of the same notes, in order." : "Read the handwriting in the picture."
        let messages = [AIMessage(role: .user, text: note, pictures: shots)]
        // A busy model (Gemini's "high demand", a rate limit, a dropped connection) is asked once more after a pause when
        // it is the only one; otherwise the next provider that is set up is asked straight away.
        let attempts = providers.count == 1 ? [providers[0], providers[0]] : providers
        var failures: [(AIProvider, Error)] = []
        for (index, provider) in attempts.enumerated() {
            try Task.checkCancellation()
            if index > 0, provider == attempts[index - 1] { try await Task.sleep(for: .seconds(2)) }
            let client = AIClient(provider)
            do {
                let answer = try await client.answer(system: instructions, messages: messages, json: true, maxTokens: 2048)
                return parse(answer.text, model: AIClient.label(provider, model: answer.model))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failures.append((provider, error))
            }
        }
        throw AIFailure(message: failureMessage(failures))
    }

    /// What went wrong, naming each provider asked when more than one was.
    static func failureMessage(_ failures: [(AIProvider, Error)]) -> String {
        var seen: [AIProvider] = []
        let lines = failures.filter { failure in
            guard !seen.contains(failure.0) else { return false }
            seen.append(failure.0)
            return true
        }
        guard lines.count > 1 else { return failures.last?.1.localizedDescription ?? "" }
        return lines.map { "\($0.0.title): \($0.1.localizedDescription)" }.joined(separator: "\n")
    }

    /// The reading from the model's reply. A reply that isn't the JSON asked for is taken as the TeX itself.
    static func parse(_ reply: String, model: String) -> Reading {
        guard let object = AIClient.jsonObject(in: reply), let latex = object["latex"]?.stringValue else {
            let bare = stripped(reply)
            return Reading(latex: bare, functions: MathExpression.functions(in: bare), model: model)
        }
        let listed = object["functions"]?.arrayValue?.compactMap(\.stringValue).filter { (try? MathExpression($0)) != nil } ?? []
        let clean = stripped(latex)
        return Reading(latex: clean, functions: listed.isEmpty ? MathExpression.functions(in: clean) : listed, model: model)
    }

    /// TeX without the fences and dollar signs a model sometimes wraps it in.
    static func stripped(_ text: String) -> String {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            text = text.components(separatedBy: .newlines).dropFirst().filter { !$0.hasPrefix("```") }.joined(separator: "\n")
        }
        for (open, close) in [("$$", "$$"), ("\\[", "\\]"), ("$", "$")] where text.hasPrefix(open) && text.hasSuffix(close) && text.count > open.count + close.count {
            text = String(text.dropFirst(open.count).dropLast(close.count))
            break
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The TeX as a text box's text: each line a displayed formula, so it is set as maths on the page.
    static func boxText(_ latex: String) -> String {
        latex.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { "$$\($0)$$" }
            .joined(separator: "\n")
    }
}
