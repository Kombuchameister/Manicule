import PencilKit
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

    func testARetiredModelPointsToItsSuccessor() {
        let message = "This model models/gemini-4-argon is no longer available to new users. Please update your code to use models/gemini-4-carbon for the latest features and improvements. We recommend you to use the Interactions API (https://aistudio.google.com/docs)."
        XCTAssertTrue(DeepThinker.isGone(message))
        XCTAssertEqual(DeepThinker.suggested(in: message), "models/gemini-4-carbon")
        XCTAssertNil(DeepThinker.suggested(in: "Quota exceeded."))
        XCTAssertFalse(DeepThinker.isGone("Quota exceeded."))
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

    /// A Notability export flattens its handwriting into the PDF, so an imported page with no ink of its own still has
    /// writing on it, and Show All Pages must send it.
    func testShowAllPagesCountsImportedPDFPagesButNotBlankPaper() {
        let size = CGSize(width: 600, height: 800)
        let pdf = NotebookPage(background: .pdf(file: "import.pdf", index: 3), paperColor: .white, size: size)
        let picture = NotebookPage(background: .image(file: "scan.jpg"), paperColor: .white, size: size)
        let paper = NotebookPage.template(.grid, color: .white, size: .a4)
        XCTAssertTrue(TutorSession.hasSomething(pdf, ink: PKDrawing()))
        XCTAssertTrue(TutorSession.hasSomething(picture, ink: PKDrawing()))
        XCTAssertFalse(TutorSession.hasSomething(paper, ink: PKDrawing()))
    }
}

@MainActor
final class ChatGPTThinkerTests: XCTestCase {
    func testTheSignInAsksForCodesAccessWithPKCEAndComesBackToLocalhost() throws {
        let pkce = ChatGPTAuth.PKCE.make()
        XCTAssertEqual(pkce.verifier.count, 64)
        XCTAssertFalse(pkce.challenge.contains("="))
        let url = ChatGPTAuth.authorizeURL(state: "s1", pkce: pkce)
        let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(url.host, "auth.openai.com")
        XCTAssertEqual(items["redirect_uri"], "http://localhost:1455/auth/callback")
        XCTAssertEqual(items["code_challenge"], pkce.challenge)
        XCTAssertEqual(items["code_challenge_method"], "S256")
        XCTAssertEqual(items["state"], "s1")
        XCTAssertTrue(items["scope"]?.contains("offline_access") == true)
    }

    func testTheCallbackGivesItsCodeOnlyForTheSignInThatWasStarted() {
        XCTAssertEqual(try? ChatGPTAuth.code(fromRequestLine: "GET /auth/callback?code=abc&state=s1 HTTP/1.1", state: "s1").get(), "abc")
        XCTAssertNil(try? ChatGPTAuth.code(fromRequestLine: "GET /auth/callback?code=abc&state=other HTTP/1.1", state: "s1").get())
        XCTAssertNil(try? ChatGPTAuth.code(fromRequestLine: "GET /favicon.ico HTTP/1.1", state: "s1").get())
        if case .failure(let failure) = ChatGPTAuth.code(fromRequestLine: "GET /auth/callback?error=access_denied&error_description=Denied HTTP/1.1", state: "s1") {
            XCTAssertEqual(failure.message, "Denied")
        } else {
            XCTFail("an error from OpenAI is a failure")
        }
    }

    func testTheAccountAndPlanAreReadFromTheIDToken() throws {
        func jwt(_ claims: String) -> String {
            "e30." + ChatGPTAuth.base64URL(Data(claims.utf8)) + ".sig"
        }
        let response: JSONValue = .object([
            "access_token": .string(jwt(#"{"exp": 2000000000}"#)),
            "refresh_token": .string("r1"),
            "id_token": .string(jwt(#"{"https://api.openai.com/auth": {"chatgpt_account_id": "acct-1", "chatgpt_plan_type": "pro"}}"#)),
        ])
        let tokens = try XCTUnwrap(ChatGPTAuth.tokens(from: response))
        XCTAssertEqual(tokens.accountID, "acct-1")
        XCTAssertEqual(tokens.plan, "pro")
        XCTAssertEqual(tokens.refresh, "r1")
        XCTAssertEqual(tokens.expires, Date(timeIntervalSince1970: 2_000_000_000))

        let renewed = try XCTUnwrap(ChatGPTAuth.tokens(from: .object(["access_token": .string(jwt("{}")), "expires_in": .number(60)]), keeping: tokens))
        XCTAssertEqual(renewed.refresh, "r1", "a refresh that sends no new refresh token keeps the old one")
        XCTAssertEqual(renewed.accountID, "acct-1")
    }

    func testTheModelCodexListsFirstIsChosen() {
        let models: [JSONValue] = [
            .object(["slug": .string("gpt-mini"), "priority": .number(5), "visibility": .string("list")]),
            .object(["slug": .string("gpt-hidden"), "priority": .number(0), "visibility": .string("hide")]),
            .object(["slug": .string("gpt-best"), "priority": .number(1), "visibility": .string("list")]),
        ]
        XCTAssertEqual(DeepThinker.chooseChatGPT(from: models), "gpt-best")
        XCTAssertNil(DeepThinker.chooseChatGPT(from: []))
    }

    func testTheRequestSendsPicturesAndAsksForHighReasoning() {
        let request = DeepThinker.chatGPTRequest(model: "gpt-best", question: "Why SU(2)?", context: "", pictures: [Data([1, 2])], seen: "The screen.")
        XCTAssertEqual(request["model"]?.stringValue, "gpt-best")
        XCTAssertEqual(request["reasoning"]?["effort"]?.stringValue, "high")
        XCTAssertEqual(request["stream"]?.boolValue, true)
        XCTAssertEqual(request["store"]?.boolValue, false)
        let content = request["input"]?.arrayValue?.first?["content"]?.arrayValue ?? []
        XCTAssertEqual(content.first?["image_url"]?.stringValue, "data:image/jpeg;base64,AQI=")
        XCTAssertEqual(content.last?["text"]?.stringValue, "Why SU(2)?\n\nThe screen.")
    }

    func testTheAnswerIsPiecedTogetherFromTheEventStream() {
        let stream = """
        event: response.created
        data: {"type":"response.created"}

        data: {"type":"response.output_text.delta","delta":"$$U = "}

        data: {"type":"response.output_text.delta","delta":"e^{-i\\\\theta J}$$"}

        data: {"type":"response.completed"}
        """
        XCTAssertEqual(DeepThinker.chatGPTText(ofStream: stream), "$$U = e^{-i\\theta J}$$")
        XCTAssertNil(DeepThinker.chatGPTText(ofStream: "data: {\"type\":\"response.completed\"}"))
    }
}
