import XCTest
@testable import Manicule

@MainActor
final class AIModelCatalogTests: XCTestCase {
    private func geminiModel(_ name: String, displayName: String, methods: [String]) -> JSONValue {
        .object([
            "name": .string(name),
            "displayName": .string(displayName),
            "supportedGenerationMethods": .array(methods.map(JSONValue.string)),
        ])
    }

    func testGeminiModelsSplitIntoConcreteStandardAndLiveVariants() {
        let raw: [JSONValue] = [
            geminiModel("models/gemini-2.0-flash-live-001", displayName: "Gemini 2.0 Flash Live", methods: ["bidiGenerateContent"]),
            geminiModel("models/gemini-4-live", displayName: "Gemini 4 Live", methods: ["bidiGenerateContent"]),
            geminiModel("models/gemini-2.5-flash-native-audio-preview-12-2025", displayName: "Gemini 2.5 Flash Live", methods: ["bidiGenerateContent"]),
            geminiModel("models/gemini-flash-latest", displayName: "Gemini Flash Latest", methods: ["generateContent"]),
            geminiModel("models/gemini-2.5-flash", displayName: "Gemini 2.5 Flash", methods: ["generateContent"]),
            geminiModel("models/gemini-4-hydrogen", displayName: "Gemini 4 Hydrogen", methods: ["generateContent"]),
            geminiModel("models/gemini-2.5-flash-lite", displayName: "Gemini 2.5 Flash-Lite", methods: ["generateContent"]),
            geminiModel("models/gemini-2.5-flash-preview-tts", displayName: "Gemini 2.5 Flash TTS", methods: ["generateContent"]),
            geminiModel("models/text-embedding-004", displayName: "Embedding", methods: ["embedContent"]),
            geminiModel("models/gemini-2.5-pro", displayName: "Gemini Pro", methods: ["generateContent"]),
            geminiModel("models/gemini-pro-latest", displayName: "Gemini Pro", methods: ["generateContent"]),
        ]

        let parsed = AIModelCatalog.parseGeminiModels(raw)

        XCTAssertEqual(
            parsed.live.map(\.id),
            ["gemini-4-live", "gemini-2.5-flash-native-audio-preview-12-2025", "gemini-2.0-flash-live-001"]
        )

        let standardIDs = parsed.standard.map(\.id)
        XCTAssertTrue(standardIDs.contains("gemini-4-hydrogen"))
        XCTAssertTrue(standardIDs.contains("gemini-2.5-pro"))
        XCTAssertTrue(standardIDs.contains("gemini-2.5-flash"))
        XCTAssertTrue(standardIDs.contains("gemini-2.5-flash-lite"))
        XCTAssertTrue(standardIDs.contains("gemini-flash-latest"))
        XCTAssertTrue(standardIDs.contains("gemini-pro-latest"))
        XCTAssertFalse(standardIDs.contains("gemini-2.5-flash-preview-tts"))
        XCTAssertFalse(standardIDs.contains("gemini-4-live"))
        XCTAssertEqual(standardIDs.first, "gemini-4-hydrogen", "newest flagship model sorts first")

        let disambiguatedNames = parsed.standard.filter { $0.id == "gemini-2.5-pro" || $0.id == "gemini-pro-latest" }.map(\.name)
        XCTAssertEqual(Set(disambiguatedNames), ["Gemini Pro (gemini-2.5-pro)", "Gemini Pro (gemini-pro-latest)"])
    }

    func testOpenAIModelsSplitIntoStandardChatAndRealtimeModels() {
        let raw: [JSONValue] = [
            .object(["id": .string("gpt-5-2026-08-01"), "created": .number(2000)]),
            .object(["id": .string("gpt-5"), "created": .number(1900)]),
            .object(["id": .string("o4-mini"), "created": .number(1800)]),
            .object(["id": .string("gpt-4o"), "created": .number(1500)]),
            .object(["id": .string("gpt-realtime"), "created": .number(1950)]),
            .object(["id": .string("gpt-4o-realtime-preview-2025-06-03"), "created": .number(1700)]),
            .object(["id": .string("gpt-4o-mini-transcribe"), "created": .number(1750)]),
            .object(["id": .string("whisper-1"), "created": .number(1000)]),
            .object(["id": .string("text-embedding-3-large"), "created": .number(1200)]),
            .object(["id": .string("gpt-5-codex"), "created": .number(1960)]),
        ]

        let parsed = AIModelCatalog.parseOpenAIModels(raw)

        XCTAssertEqual(parsed.live.map(\.id), ["gpt-realtime", "gpt-4o-realtime-preview-2025-06-03"])
        XCTAssertEqual(parsed.standard.map(\.id), ["gpt-5", "o4-mini", "gpt-4o", "gpt-5-2026-08-01"],
                       "non-dated aliases precede dated snapshots, non-chat models excluded")
    }

    func testAnthropicCustomAndRealtimeURLParsing() {
        let anthropicRaw: [JSONValue] = [
            .object(["id": .string("claude-sonnet-5-5"), "display_name": .string("Claude Sonnet 5.5")]),
            .object(["id": .string("claude-haiku-4-5"), "display_name": .string("Claude Haiku 4.5")]),
        ]
        let anthropic = AIModelCatalog.parseAnthropicModels(anthropicRaw)
        XCTAssertEqual(anthropic.map(\.id), ["claude-sonnet-5-5", "claude-haiku-4-5"])
        XCTAssertEqual(anthropic.first?.name, "Claude Sonnet 5.5")

        let customBody: JSONValue = .object([
            "data": .array([
                .object(["id": .string("openai/gpt-5")]),
                .object(["id": .string("meta-llama/llama-3.3-70b")]),
            ]),
        ])
        XCTAssertEqual(AIModelCatalog.parseCustomModels(customBody).map(\.id), ["openai/gpt-5", "meta-llama/llama-3.3-70b"])

        let wsURL = URL(string: "wss://api.x.ai/v1/realtime?model=grok-voice")!
        XCTAssertEqual(AIModelCatalog.customRealtimeModelsURL(from: wsURL)?.absoluteString, "https://api.x.ai/v1/models")
    }

    func testPerUseProviderAndModelSettingsAreIndependent() {
        let defaults = UserDefaults.standard
        let keys: [String] = [
            AISettings.chatProviderKey,
            AISettings.mathProviderKey,
            AIUse.thinkHarder.providerKey,
            AIUse.wolfram.providerKey,
            AIUse.notes.modelKey(for: .gemini),
            AIUse.math.modelKey(for: .gemini),
            AIUse.thinkHarder.modelKey(for: .gemini),
            AIUse.wolfram.modelKey(for: .gemini),
            TutorSettings.liveProviderKey,
            TutorSettings.liveModelKey(for: .gemini),
        ]
        let saved = keys.map { defaults.object(forKey: $0) }
        addTeardownBlock {
            for (key, val) in zip(keys, saved) {
                if let val { defaults.set(val, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }

        AISettings.setProvider(.gemini, for: .notes)
        AISettings.setModel("models/gemini-2.5-flash", for: .notes, provider: .gemini)
        AISettings.setProvider(.gemini, for: .thinkHarder)
        AISettings.setModel("gemini-4-hydrogen", for: .thinkHarder, provider: .gemini)
        AISettings.setProvider(.gemini, for: .wolfram)
        AISettings.setModel("gemini-2.5-pro", for: .wolfram, provider: .gemini)
        AISettings.setProvider(.gemini, for: .math)
        AISettings.setModel("gemini-flash-latest", for: .math, provider: .gemini)

        XCTAssertEqual(AISettings.model(for: .notes, provider: .gemini), "gemini-2.5-flash")
        XCTAssertEqual(AISettings.model(for: .thinkHarder, provider: .gemini), "gemini-4-hydrogen")
        XCTAssertEqual(AISettings.model(for: .wolfram, provider: .gemini), "gemini-2.5-pro")
        XCTAssertEqual(AISettings.model(for: .math, provider: .gemini), "gemini-flash-latest")

        TutorSettings.setLiveProvider(.gemini)
        TutorSettings.setLiveModel("models/gemini-2.0-flash-live-001", for: .gemini)
        XCTAssertEqual(TutorSettings.liveModelID(for: .gemini), "gemini-2.0-flash-live-001")
        XCTAssertEqual(TutorSettings.liveModel, "models/gemini-2.0-flash-live-001")
        XCTAssertFalse(TutorSettings.liveModelSupportsThinkingLevel(TutorSettings.liveModel))
        XCTAssertTrue(TutorSettings.liveModelSupportsThinkingLevel("models/gemini-4-live"))
    }

    func testGeminiThinkingLevelDefaultsLabelsAndPerUsePersistence() {
        let defaults = UserDefaults.standard
        let keys = AIUse.allCases.map(AISettings.geminiThinkingKey(for:)) + [TutorSettings.geminiLiveThinkingKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        addTeardownBlock {
            for (key, val) in zip(keys, saved) {
                if let val { defaults.set(val, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        for key in keys { defaults.removeObject(forKey: key) }

        XCTAssertEqual(TutorSettings.geminiLiveThinkingLevel, .minimal)
        XCTAssertEqual(AISettings.geminiThinkingLevel(for: .thinkHarder), .high)
        XCTAssertEqual(AISettings.geminiThinkingLevel(for: .wolfram), .automatic)
        XCTAssertEqual(AISettings.geminiThinkingLevel(for: .notes), .automatic)
        XCTAssertEqual(AISettings.geminiThinkingLevel(for: .math), .automatic)

        XCTAssertEqual(GeminiThinkingLevel.minimal.label(defaultLevel: .minimal), "Minimal (Default)")
        XCTAssertEqual(GeminiThinkingLevel.high.label(defaultLevel: .minimal), "High")
        XCTAssertEqual(GeminiThinkingLevel.high.label(defaultLevel: .high), "High (Default)")
        XCTAssertEqual(GeminiThinkingLevel.automatic.label(defaultLevel: .automatic), "Auto (Default)")

        AISettings.setGeminiThinkingLevel(.medium, for: .notes)
        AISettings.setGeminiThinkingLevel(.low, for: .thinkHarder)
        TutorSettings.setGeminiLiveThinkingLevel(.high)

        XCTAssertEqual(AISettings.geminiThinkingLevel(for: .notes), .medium)
        XCTAssertEqual(AISettings.geminiThinkingLevel(for: .thinkHarder), .low)
        XCTAssertEqual(AISettings.geminiThinkingLevel(for: .wolfram), .automatic)
        XCTAssertEqual(TutorSettings.geminiLiveThinkingLevel, .high)

        // Setting back to default clears the override.
        AISettings.setGeminiThinkingLevel(.high, for: .thinkHarder)
        XCTAssertNil(defaults.object(forKey: AISettings.geminiThinkingKey(for: .thinkHarder)))
        XCTAssertEqual(AISettings.geminiThinkingLevel(for: .thinkHarder), .high)
    }
}
