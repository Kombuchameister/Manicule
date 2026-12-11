import XCTest
@testable import Manicule

@MainActor
final class AIProviderTests: XCTestCase {
    private let conversation = [
        AIMessage(role: .user, text: "What is 2 + 2?", pictures: [Data([1, 2, 3])]),
        AIMessage(role: .assistant, text: "4"),
        AIMessage(role: .user, text: "And 3 + 3?"),
    ]

    func testGeminiGetsRolesPicturesAndJSONMode() {
        let body = AIClient.geminiRequest(system: "Be brief.", messages: conversation, json: true, maxTokens: 100)
        let contents = body["contents"]?.arrayValue ?? []
        XCTAssertEqual(contents.map { $0["role"]?.stringValue }, ["user", "model", "user"])
        XCTAssertEqual(contents.first?["parts"]?.arrayValue?.first?["inlineData"]?["data"]?.stringValue, Data([1, 2, 3]).base64EncodedString())
        XCTAssertEqual(body["generationConfig"]?["responseMimeType"]?.stringValue, "application/json")
        XCTAssertNil(body["generationConfig"]?["thinkingConfig"])
        XCTAssertEqual(body["systemInstruction"]?["parts"]?.arrayValue?.first?["text"]?.stringValue, "Be brief.")

        let mediumBody = AIClient.geminiRequest(system: "Be brief.", messages: conversation, json: false, maxTokens: 100, thinkingLevel: "MEDIUM")
        XCTAssertEqual(mediumBody["generationConfig"]?["thinkingConfig"]?["thinkingLevel"]?.stringValue, "MEDIUM")

        let thinkerLow = DeepThinker.request(question: "Q", context: "", pictures: [], thinks: true, thinkingLevel: "LOW")
        XCTAssertEqual(thinkerLow["generationConfig"]?["thinkingConfig"]?["thinkingLevel"]?.stringValue, "LOW")
        let thinkerAuto = DeepThinker.request(question: "Q", context: "", pictures: [], thinks: false)
        XCTAssertNil(thinkerAuto["generationConfig"]?["thinkingConfig"])
    }

    func testChatCompletionsCarryTheSystemAndPicturesAsDataAddresses() {
        let body = AIClient.chatCompletionsRequest(model: "m", system: "Be brief.", messages: conversation, json: false, maxTokens: 100)
        let messages = body["messages"]?.arrayValue ?? []
        XCTAssertEqual(messages.map { $0["role"]?.stringValue }, ["system", "user", "assistant", "user"])
        let parts = messages[1]["content"]?.arrayValue ?? []
        XCTAssertEqual(parts.first?["image_url"]?["url"]?.stringValue, "data:image/jpeg;base64,\(Data([1, 2, 3]).base64EncodedString())")
        XCTAssertEqual(messages[3]["content"]?.stringValue, "And 3 + 3?")
        XCTAssertNil(body["response_format"])
        XCTAssertEqual(AIClient.chatCompletionsText(.object(["choices": .array([.object(["message": .object(["content": .string("6")])])])])), "6")
    }

    func testAnthropicGetsTheSystemApartAndPicturesAsBase64() {
        let body = AIClient.anthropicRequest(model: "claude-sonnet-5-5", system: "Be brief.", messages: conversation, maxTokens: 100)
        XCTAssertEqual(body["system"]?.stringValue, "Be brief.")
        XCTAssertEqual(body["max_tokens"]?.intValue, 100)
        let first = body["messages"]?.arrayValue?.first?["content"]?.arrayValue ?? []
        XCTAssertEqual(first.first?["source"]?["media_type"]?.stringValue, "image/jpeg")
        XCTAssertEqual(first.last?["text"]?.stringValue, "What is 2 + 2?")
    }

    func testTheChatGPTPlanGetsEarlierAnswersAsOutputText() {
        let body = AIClient.chatGPTRequest(.notes, system: "Be brief.", messages: conversation)
        let input = body["input"]?.arrayValue ?? []
        XCTAssertEqual(input[1]["content"]?.arrayValue?.first?["type"]?.stringValue, "output_text")
        XCTAssertEqual(input[0]["content"]?.arrayValue?.first?["type"]?.stringValue, "input_image")
    }

    func testErrorsAreReadFromEachProvidersShape() {
        XCTAssertEqual(AIClient.problem(in: Data(#"{"error":{"message":"bad key"}}"#.utf8), status: 401), "bad key")
        XCTAssertEqual(AIClient.problem(in: Data(#"{"detail":"nope"}"#.utf8), status: 400), "nope")
        XCTAssertTrue(AIClient.problem(in: Data(), status: 429).contains("limit"))
        XCTAssertEqual(AIClient.jsonObject(in: "Sure! {\"a\": 1} done")?["a"]?.intValue, 1)
    }

    // MARK: Live voice

    func testGeminiSetupBecomesARealtimeSessionUpdate() {
        let setup: JSONValue = .object([
            "systemInstruction": .object(["parts": .array([.object(["text": .string("Help with the page.")])])]),
            "tools": .array([.object(["functionDeclarations": .array([
                .object(["name": .string("write_text"), "description": .string("Write."), "behavior": .string("BLOCKING"),
                         "parameters": .object(["type": .string("OBJECT"),
                                                "properties": .object(["text": .object(["type": .string("STRING")])]),
                                                "required": .array([.string("text")])])]),
                .object(["name": .string("look_at_page"), "description": .string("Look.")]),
            ])])]),
        ])
        let update = OpenAIRealtimeClient.sessionUpdate(from: setup, model: "gpt-realtime", voice: "marin")
        XCTAssertEqual(update["type"]?.stringValue, "session.update")
        let session = update["session"]
        XCTAssertEqual(session?["instructions"]?.stringValue, "Help with the page.")
        XCTAssertEqual(session?["audio"]?["output"]?["voice"]?.stringValue, "marin")
        let tools = session?["tools"]?.arrayValue ?? []
        XCTAssertEqual(tools.map { $0["name"]?.stringValue }, ["write_text", "look_at_page"])
        XCTAssertEqual(tools[0]["parameters"]?["type"]?.stringValue, "object")
        XCTAssertEqual(tools[0]["parameters"]?["properties"]?["text"]?["type"]?.stringValue, "string")
        XCTAssertNil(tools[0]["behavior"])
        XCTAssertEqual(tools[1]["parameters"]?["type"]?.stringValue, "object")
    }

    func testMicrophoneAudioIsUpsampledToRealtimesRate() {
        let samples: [Int16] = [0, 300, 600, 900]
        var pcm = Data()
        for sample in samples { withUnsafeBytes(of: sample.littleEndian) { pcm.append(contentsOf: $0) } }
        let out = OpenAIRealtimeClient.upsampled(pcm)
        XCTAssertEqual(out.count, 12)
        let read = (0..<6).map { index in out.withUnsafeBytes { Int16(littleEndian: $0.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)) } }
        XCTAssertEqual(read, [0, 200, 400, 600, 800, 900])
    }

    // MARK: Ask Your Notes

    private func passage(_ text: String, page: Int, notebook: String = "Physics") -> NotePassage {
        NotePassage(notebookID: UUID(), notebookTitle: notebook, pageID: UUID(), pageIndex: page, text: text)
    }

    func testThePagesThatUseTheQuestionsWordsComeFirst() {
        let passages = [
            passage("Shopping list: eggs, milk, bread", page: 0),
            passage("Maxwell's equations relate electric and magnetic fields. Gauss's law for magnetism.", page: 1),
            passage("Lagrangian mechanics: the action is stationary", page: 2),
        ]
        let best = NotesRetrieval.best(passages, for: "What did I write about magnetic fields?", budget: 10_000)
        XCTAssertEqual(best.first?.pageIndex, 1)
        XCTAssertFalse(best.contains { $0.pageIndex == 0 })
    }

    func testWithNothingMatchingTheNotesAreGivenInOrderWithinTheBudget() {
        let passages = (0..<10).map { passage(String(repeating: "word ", count: 200), page: $0) }
        let best = NotesRetrieval.best(passages, for: "summarise", budget: 3_000)
        XCTAssertEqual(best.first?.pageIndex, 0)
        XCTAssertLessThan(best.reduce(0) { $0 + $1.text.count }, 3_000)
    }

    func testAcrossTheLibraryAQuestionThatMatchesNothingSendsNothing() {
        let passages = (0..<10).map { passage("Shopping list: eggs, milk, bread", page: $0) }
        XCTAssertEqual(NotesRetrieval.best(passages, for: "summarise", budget: 3_000, broadly: false), [])
        XCTAssertFalse(NotesRetrieval.best(passages, for: "What do I need from the shop? Milk?", budget: 3_000, broadly: false).isEmpty)
    }

    func testMathToTeXAsksOnlyTheProviderChosen() {
        let defaults = UserDefaults.standard, keys = [AISettings.mathProviderKey, AISettings.customBaseURLKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        addTeardownBlock { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
        defaults.set(AIProvider.custom.rawValue, forKey: AISettings.mathProviderKey)
        defaults.removeObject(forKey: AISettings.customBaseURLKey)
        XCTAssertNil(AISettings.mathProvider, "one not set up isn't stood in for by another")
        XCTAssertEqual(AIProvider.offered.contains(.chatGPT), ChatGPTAuth.isOffered)
    }

    func testCitationsAreReadFromTheAnswer() {
        XCTAssertEqual(NotesRetrieval.cited(in: "Gauss [2]. Faraday [1, 3] and [4-6]."), [2, 1, 3, 4, 5, 6])
        XCTAssertEqual(NotesRetrieval.cited(in: "No sources."), [])
    }

    func testWordsAreStemmedAndCommonOnesLeftOut() {
        XCTAssertEqual(NotesRetrieval.terms("The Fields were Changing"), ["field", "chang"])
        XCTAssertEqual(NotesRetrieval.stem("theories"), "theory")
    }
}
