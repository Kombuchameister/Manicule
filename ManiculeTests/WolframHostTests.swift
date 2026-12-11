import PencilKit
import XCTest
@testable import Manicule

@MainActor
final class WolframHostTests: XCTestCase {
    func testAResultIsReadWithItsTeXAndMessages() throws {
        let data = Data(#"{"ok":true,"tex":"\\frac{x^3}{3}","text":"x^3\/3","messages":["Power::infy : Infinite expression 1/0 encountered."],"seconds":0.02}"#.utf8)
        let result = try WolframHost.parse(data, status: 200)
        XCTAssertEqual(result.tex, "\\frac{x^3}{3}")
        XCTAssertEqual(result.text, "x^3/3")
        XCTAssertEqual(result.messages.count, 1)
        XCTAssertEqual(result.seconds, 0.02, accuracy: 0.0001)
    }

    func testTheHostsErrorIsPassedOnWithItsMessages() {
        let data = Data(#"{"ok":false,"error":"Not allowed on this host: Run.","messages":["Run::x : y"]}"#.utf8)
        XCTAssertThrowsError(try WolframHost.parse(data, status: 200)) { error in
            XCTAssertEqual(error.localizedDescription, "Not allowed on this host: Run. Run::x : y")
        }
        XCTAssertThrowsError(try WolframHost.parse(Data(#"{"ok":false,"error":"Wrong or missing token."}"#.utf8), status: 401)) { error in
            XCTAssertEqual(error.localizedDescription, "Wrong or missing token.")
        }
        XCTAssertThrowsError(try WolframHost.parse(Data("<html>".utf8), status: 502))
    }

    func testATextBoxKeepsTheCodeThatProducedItThroughSaving() throws {
        var box = TextBox(string: "$$\\frac{2}{5}$$")
        box.wolframCode = "Integrate[Sin[x]^2 Exp[-x], {x, 0, Infinity}]"
        box.wolframLHS = "\\int_0^\\infty \\sin^2 x\\, e^{-x}\\,dx"
        let item = PageItem(content: .text(box), center: CGPoint(x: 100, y: 100), size: CGSize(width: 120, height: 40))
        let back = try XCTUnwrap(PageItem(json: item.json))
        XCTAssertEqual(back.text?.wolframCode, box.wolframCode)
        XCTAssertEqual(back.text?.wolframLHS, box.wolframLHS)
        XCTAssertFalse(back.text?.wolframFinishesLine ?? true)
        XCTAssertNil(item.json["wolframFinishesLine"], "a result shown after its left side saves no flag")
        XCTAssertEqual(back.json, PageItem(json: back.json)?.json)

        // A result that finishes the user's line keeps what it computes for the code window, and says so.
        box.wolframFinishesLine = true
        let finishing = try XCTUnwrap(PageItem(json: PageItem(content: .text(box), center: .zero, size: CGSize(width: 120, height: 40)).json))
        XCTAssertTrue(finishing.text?.wolframFinishesLine ?? false)
        XCTAssertEqual(finishing.text?.wolframLHS, box.wolframLHS)

        let plain = PageItem(content: .text(TextBox(string: "Oats")), center: .zero, size: CGSize(width: 50, height: 20))
        XCTAssertNil(plain.json["wolfram"], "a box with no code is saved as before")
        XCTAssertNil(PageItem(json: plain.json)?.text?.wolframCode)
    }

    func testTheAssistantIsToldAboutWolframOnlyWhenItIsAvailable() {
        XCTAssertFalse(TutorSession.instructions(for: .assistant).contains("run_wolfram"))
        XCTAssertTrue(TutorSession.instructions(for: .assistant, computes: true).contains("run_wolfram"))
    }

    func testAResultIsSetAfterWhatWasComputed() {
        XCTAssertEqual(TutorSession.wolframEquation(lhs: nil, result: "\\frac{1}{2}"), "\\frac{1}{2}")
        XCTAssertEqual(TutorSession.wolframEquation(lhs: "  ", result: "x"), "x")
        XCTAssertEqual(TutorSession.wolframEquation(lhs: "$$\\int_0^1 x\\,dx =$$", result: "\\frac{1}{2}"), "\\int_0^1 x\\,dx = \\frac{1}{2}")
    }

    func testABoxOfFormulasAloneIsAsWideAsTheyAreSet() {
        XCTAssertTrue(TextBox(string: "$$\\frac{\\sqrt{\\pi}}{\\sqrt{a}}$$").isFormulaOnly)
        XCTAssertTrue(TextBox(string: " $x^2$\n$$y$$ ").isFormulaOnly)
        XCTAssertFalse(TextBox(string: "Area $x^2$").isFormulaOnly)
        XCTAssertFalse(TextBox(string: "Oats").isFormulaOnly)
        XCTAssertFalse(TextBox(string: "\\$5").isFormulaOnly)

        let wide = PageItem(content: .text(TextBox(string: "$$\\frac{\\sqrt{\\pi}}{\\sqrt{a}}$$")), center: CGPoint(x: 300, y: 100), size: CGSize(width: 400, height: 60))
        let fitted = wide.fittedToFormulas(limit: 900)
        XCTAssertLessThan(fitted.size.width, 120)
        XCTAssertEqual(fitted.center.x - fitted.size.width / 2, 100, accuracy: 0.5, "it keeps its left edge")
        let words = PageItem(content: .text(TextBox(string: "Oats")), center: .zero, size: CGSize(width: 400, height: 20))
        XCTAssertEqual(words.fittedToFormulas(limit: 900), words)
    }

    func testTheSourceOfAFormulaIsWiderWhileTyped() {
        let box = TextBox(string: "$$\\frac{\\sqrt{\\pi}}{\\sqrt{a}}$$")
        XCTAssertGreaterThan(box.typedWidth(limit: 900), box.naturalWidth(limit: 900) * 2)
        XCTAssertEqual(box.typedWidth(limit: 50), 50)
    }

    func testTheAssistantIsHandedTheCodeAndWhereTheResultIs() {
        let item = ItemSelection(pageID: UUID(), itemID: UUID())
        let onPage = TutorSession.wolframContext(code: "Integrate[x, {x, 0, 1}]", lhs: "\\int_0^1 x\\,dx", item: item)
        XCTAssertTrue(onPage.contains("Integrate[x, {x, 0, 1}]"))
        XCTAssertTrue(onPage.contains(item.itemID.uuidString))
        XCTAssertTrue(onPage.contains("replaces"))
        let inPanel = TutorSession.wolframContext(code: "1 + 1", lhs: nil, item: nil)
        XCTAssertFalse(inPanel.contains("replaces"))
        XCTAssertTrue(TutorSession.instructions(for: .assistant, computes: true).contains("request"))
    }

    /// The thinking model writes the Wolfram code from the page: its JSON answer is read fenced or not, a problem it
    /// reports comes back as such, and text with no code is nothing.
    func testTheThinkersWolframAnswerIsRead() {
        let fenced = "```json\n{\"code\": \"Integrate[x, {x, 0, 1}]\", \"lhs\": \"\\\\int_0^1 x\\\\,dx\", \"finishes_line\": true, \"x\": 412, \"y\": 300}\n```"
        XCTAssertEqual(DeepThinker.wolframAnswer(in: fenced),
                       .plan(DeepThinker.WolframPlan(code: "Integrate[x, {x, 0, 1}]", lhs: "\\int_0^1 x\\,dx", finishesLine: true, x: 412, y: 300)))
        XCTAssertEqual(DeepThinker.wolframAnswer(in: "{\"code\": \"1 + 1\", \"lhs\": \"\"}"), .plan(DeepThinker.WolframPlan(code: "1 + 1")))
        XCTAssertEqual(DeepThinker.wolframAnswer(in: "{\"problem\": \"The upper limit is illegible.\"}"), .problem("The upper limit is illegible."))
        XCTAssertNil(DeepThinker.wolframAnswer(in: "The integral is 1/2."))
        XCTAssertNil(DeepThinker.wolframAnswer(in: "{\"code\": \"  \"}"))
    }

    /// A Wolfram request goes to the thinker with its own brief, on every provider.
    func testTheWolframBriefReplacesTheThinkHarderBrief() {
        let gemini = DeepThinker.request(question: "Q", context: "", pictures: [], brief: DeepThinker.wolframBrief)
        XCTAssertEqual(gemini["systemInstruction"]?["parts"]?.arrayValue?.first?["text"]?.stringValue, DeepThinker.wolframBrief)
        let chatGPT = DeepThinker.chatGPTRequest(ChatGPTPin(model: "m", effort: "high"), question: "Q", context: "", pictures: [], seen: "", brief: DeepThinker.wolframBrief)
        XCTAssertEqual(chatGPT["instructions"]?.stringValue, DeepThinker.wolframBrief)
        XCTAssertTrue(DeepThinker.wolframBrief.contains("Subscript[k, \"E\"]"))
        XCTAssertTrue(DeepThinker.wolframBrief.contains("\\[CapitalLambda]"))
        XCTAssertEqual(DeepThinker.request(question: "Q", context: "", pictures: [])["systemInstruction"]?["parts"]?.arrayValue?.first?["text"]?.stringValue,
                       DeepThinker.brief)
    }

    func testTheWakeListenerIsOnePortBelowTheHost() {
        XCTAssertEqual(WolframHost.wakeURL(for: URL(string: "http://mac.tail1234.ts.net:8765")!)?.absoluteString, "http://mac.tail1234.ts.net:8764/wake")
        XCTAssertEqual(WolframHost.wakeURL(for: URL(string: "http://100.1.2.3:9000/")!)?.absoluteString, "http://100.1.2.3:8999/wake")
        XCTAssertTrue(WolframHost.isNotRunning(URLError(.cannotConnectToHost)))
        XCTAssertFalse(WolframHost.isNotRunning(URLError(.timedOut)), "a run that timed out is still running on the host")
    }

    func testADisplayedFormulaKeepsItsFullSizeUnlessPunctuationFollows() {
        XCTAssertTrue(TextBox.isPunctuated(after: 0, in: "  ."))
        XCTAssertTrue(TextBox.isPunctuated(after: 0, in: ","))
        XCTAssertFalse(TextBox.isPunctuated(after: 0, in: ""))
        XCTAssertFalse(TextBox.isPunctuated(after: 0, in: " and"))
        var box = TextBox(string: "$$\\frac{\\sqrt{\\pi}}{\\sqrt{a}}$$")
        box.fontSize = 60
        let natural = box.naturalWidth(limit: 900)
        XCTAssertEqual(box.height(width: natural + 4), box.height(width: 900), accuracy: 0.5, "sized to itself, it isn't shrunk")
    }

    func testAThingOnThePageIsCopiedAndPastedAsANewOne() throws {
        let saved = InkClipboard.pasteboard
        InkClipboard.pasteboard = UIPasteboard.withUniqueName()
        defer { InkClipboard.pasteboard = saved }
        var box = TextBox(string: "$$x^2$$")
        box.wolframCode = "x^2"
        let item = PageItem(content: .text(box), center: CGPoint(x: 50, y: 60), size: CGSize(width: 40, height: 30))
        XCTAssertFalse(ItemClipboard.hasItem)
        XCTAssertTrue(ItemClipboard.copy(item))
        XCTAssertTrue(ItemClipboard.hasItem)
        XCTAssertEqual(InkClipboard.pasteboard.string, "$$x^2$$", "other apps get its words")
        let pasted = try XCTUnwrap(ItemClipboard.item())
        XCTAssertNotEqual(pasted.id, item.id)
        XCTAssertEqual(pasted.text?.wolframCode, "x^2")
        XCTAssertEqual(pasted.size, item.size)
    }

    func testWolframLanguageIsRefusedWhereTeXBelongs() {
        XCTAssertTrue(TutorSession.looksLikeWolframLanguage("Inactive[Integrate][kE^3/(kE^2 + m^2), {kE, 0, 1}]"))
        XCTAssertTrue(TutorSession.looksLikeWolframLanguage("Integrate[x^2, x]"))
        XCTAssertFalse(TutorSession.looksLikeWolframLanguage("\\int_0^\\Lambda \\frac{k_E^3}{k_E^2+m^2}\\,dk_E"))
        XCTAssertFalse(TutorSession.looksLikeWolframLanguage("\\mathcal{D}[f] = \\exp[x]"))
        XCTAssertTrue(TutorSession.wolframLanguageRefusal(computes: true).contains("run_wolfram"))
        XCTAssertFalse(TutorSession.wolframLanguageRefusal(computes: false).contains("run_wolfram"))
    }

    func testASubscriptedGreekResultCanBeSet() throws {
        let font = UIFont.systemFont(ofSize: 18)
        XCTAssertNotNil(MathFormula("\\frac{1}{2} \\left(\\Lambda _{\\text{E}}^2+m^2 \\log \\left(\\frac{m^2}{\\Lambda _{\\text{E}}^2+m^2}\\right)\\right)",
                                    size: 18, display: true, textFont: font))
    }

    func testTheBarsOfAnEqualsSignAreFoundTogether() {
        func bar(_ x: CGFloat, _ y: CGFloat, width: CGFloat = 20) -> PKStroke {
            let points = [CGPoint(x: x, y: y), CGPoint(x: x + width, y: y)].enumerated().map { index, point in
                PKStrokePoint(location: point, timeOffset: Double(index) * 0.05, size: CGSize(width: 2, height: 2), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
            }
            return PKStroke(ink: PKInk(.pen, color: .black), path: PKStrokePath(controlPoints: points, creationDate: .now))
        }
        let top = bar(100, 100), bottom = bar(101, 108), far = bar(100, 160), letter = bar(60, 104, width: 15)
        let sign = TutorSession.equalsSign(around: top, in: [top, bottom, far, letter])
        XCTAssertEqual(sign.midY, 104, accuracy: 2, "between its two bars")
        XCTAssertGreaterThan(sign.minX, 90, "not the writing before it")
        XCTAssertLessThan(sign.maxY, 120, "not a line further down")
    }

    @MainActor
    func testWolframModelSettingIsIndependentFromThinkHarder() {
        let defaults = UserDefaults.standard
        let keys = [
            AIUse.wolfram.providerKey,
            AIUse.thinkHarder.providerKey,
            AIUse.wolfram.modelKey(for: .gemini),
            AIUse.thinkHarder.modelKey(for: .gemini),
            "tutor.thinker",
            "tutor.wolfram.model",
        ]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer {
            for use in ChatGPTPin.Use.allCases {
                defaults.removeObject(forKey: use.modelKey)
                defaults.removeObject(forKey: use.effortKey)
            }
            for (key, value) in zip(keys, saved) {
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }

        XCTAssertEqual(ChatGPTPin.wolfram, ChatGPTPin(model: "gpt-6-luna", effort: "medium"))
        XCTAssertEqual(ChatGPTPin.thinkHarder, ChatGPTPin(model: "gpt-6.2-sol", effort: "high"))

        defaults.set("gpt-6-luna", forKey: ChatGPTPin.Use.wolfram.modelKey)
        defaults.set("low", forKey: ChatGPTPin.Use.wolfram.effortKey)
        XCTAssertEqual(ChatGPTPin.wolfram, ChatGPTPin(model: "gpt-6-luna", effort: "low"))
        XCTAssertEqual(ChatGPTPin.thinkHarder, ChatGPTPin(model: "gpt-6.2-sol", effort: "high"))

        AISettings.setProvider(.gemini, for: .thinkHarder)
        AISettings.setModel("gemini-4-hydrogen", for: .thinkHarder, provider: .gemini)
        AISettings.setProvider(.openAI, for: .wolfram)
        AISettings.setModel("gpt-5-mini", for: .wolfram, provider: .openAI)
        XCTAssertEqual(AISettings.provider(for: .thinkHarder), .gemini)
        XCTAssertEqual(AISettings.model(for: .thinkHarder, provider: .gemini), "gemini-4-hydrogen")
        XCTAssertEqual(AISettings.provider(for: .wolfram), .openAI)
        XCTAssertEqual(AISettings.model(for: .wolfram, provider: .openAI), "gpt-5-mini")

        // Legacy migration fallback when new keys are absent.
        defaults.removeObject(forKey: AIUse.wolfram.providerKey)
        defaults.removeObject(forKey: AIUse.thinkHarder.providerKey)
        defaults.removeObject(forKey: AIUse.wolfram.modelKey(for: .gemini))
        defaults.set("gemini", forKey: "tutor.thinker")
        defaults.set("geminiPro", forKey: "tutor.wolfram.model")
        XCTAssertEqual(AISettings.provider(for: .thinkHarder), .gemini)
        XCTAssertEqual(AISettings.provider(for: .wolfram), .gemini)
        XCTAssertEqual(AISettings.model(for: .wolfram, provider: .gemini), "gemini-4-hydrogen")
    }
}
