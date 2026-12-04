import XCTest
@testable import OwlLuna

@MainActor
final class DeepThinkerTests: XCTestCase {
    private func model(_ name: String, _ methods: [String] = ["generateContent", "countTokens"]) -> JSONValue {
        .object(["name": .string(name), "supportedGenerationMethods": .array(methods.map { .string($0) })])
    }

    func testTheNewestProModelIsChosenOverFlashPreviewsAndLiveModels() {
        let models = [
            model("models/gemini-2.5-pro"),
            model("models/gemini-4-flash"),
            model("models/gemini-4-pro-preview-11-2026"),
            model("models/gemini-4-pro"),
            model("models/gemini-4-live", ["bidiGenerateContent"]),
            model("models/gemini-4-pro-tts"),
            model("models/gemini-4-flash-image"),
            model("models/gemini-embedding-001", ["embedContent"]),
            model("models/gemini-pro-latest"),
        ]
        XCTAssertEqual(DeepThinker.choose(from: models), "models/gemini-4-pro")
    }

    func testAPreviewIsTakenWhenItIsTheNewestThereIs() {
        let models = [model("models/gemini-3-pro"), model("models/gemini-4-pro-preview")]
        XCTAssertEqual(DeepThinker.choose(from: models), "models/gemini-4-pro-preview")
    }

    func testNothingUsableMeansNoChoice() {
        XCTAssertNil(DeepThinker.choose(from: [model("models/gemini-4-live", ["bidiGenerateContent"])]))
        XCTAssertNil(DeepThinker.choose(from: []))
    }

    func testTheRequestCarriesTheBriefThePictureTheQuestionAndHighThinking() {
        let picture = Data([0xFF, 0xD8, 0xFF]), page = Data([0xFF, 0xD8, 0x01])
        let request = DeepThinker.request(question: "Derive the spin-1/2 rotation operator.", context: "Units with ħ = 1.",
                                          pictures: [page, picture], seen: "Every page, then the screen.")
        let parts = request["contents"]?.arrayValue?.first?["parts"]?.arrayValue ?? []
        XCTAssertEqual(parts.count, 3, "two pictures, then the question")
        XCTAssertEqual(parts[0]["inlineData"]?["data"]?.stringValue, page.base64EncodedString())
        XCTAssertEqual(parts[1]["inlineData"]?["data"]?.stringValue, picture.base64EncodedString())
        XCTAssertEqual(parts.first?["inlineData"]?["mimeType"]?.stringValue, "image/jpeg")
        let text = parts.last?["text"]?.stringValue ?? ""
        XCTAssertTrue(text.hasPrefix("Derive the spin-1/2 rotation operator."))
        XCTAssertTrue(text.contains("ħ = 1"))
        XCTAssertTrue(text.hasSuffix("Every page, then the screen."))
        XCTAssertEqual(request["generationConfig"]?["thinkingConfig"]?["thinkingLevel"]?.stringValue, "HIGH")
        XCTAssertEqual(request["systemInstruction"]?["parts"]?.arrayValue?.first?["text"]?.stringValue, DeepThinker.brief)

        let plain = DeepThinker.request(question: "Q", context: "", pictures: [], seen: "ignored without pictures", thinks: false)
        XCTAssertEqual(plain["contents"]?.arrayValue?.first?["parts"]?.arrayValue?.count, 1)
        XCTAssertEqual(plain["contents"]?.arrayValue?.first?["parts"]?.arrayValue?.first?["text"]?.stringValue, "Q")
        XCTAssertNil(plain["generationConfig"]?["thinkingConfig"])
        XCTAssertTrue(TutorSession.thinkHarderInstructions.contains("\"notebook\""))
    }

    func testTheAnswerLeavesThoughtsOut() {
        let response: JSONValue = .object(["candidates": .array([.object(["content": .object(["parts": .array([
            .object(["text": .string("Weighing the cover map…"), "thought": .bool(true)]),
            .object(["text": .string("$$U(\\theta) = e^{-i\\theta\\sigma_z/2}$$")]),
            .object(["text": .string("\n")]),
        ])])])])])
        XCTAssertEqual(DeepThinker.text(of: response), "$$U(\\theta) = e^{-i\\theta\\sigma_z/2}$$")
        XCTAssertNil(DeepThinker.text(of: .object(["candidates": .array([])])))
    }

    func testTheLiveModelIsToldToUseTheToolOnlyWhileThinkHarderIsOn() {
        XCTAssertTrue(TutorSession.instructions(for: .assistant, thinksHarder: true).contains("think_hard"))
        XCTAssertFalse(TutorSession.instructions(for: .assistant, thinksHarder: false).contains("think_hard"))
    }
}
