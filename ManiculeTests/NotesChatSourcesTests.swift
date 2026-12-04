import XCTest
import PDFKit
@testable import Manicule

/// Ask Your Notes is answered from every kind of page: an imported PDF's own text, what is read off a scanned PDF or a
/// photo, typed text boxes and handwriting, whether or not the library had read them for search yet. And each answer
/// names the model that gave it.
@MainActor
final class NotesChatSourcesTests: XCTestCase {
    private let paper = PageDefaults(template: .blank, paperColor: .white, pageSize: .letter)
    private let letter = CGSize(width: 612, height: 792)
    private let lecture = """
        Lecture 7: Quantum circuits. A controlled phase gate adds a relative phase to the branch where the control \
        qubit is one. The Hadamard gate maps the computational basis to the plus and minus states.
        """

    /// A PDF of one page, drawn by `draw`.
    private func pdf(_ draw: @escaping (CGRect) -> Void) throws -> Data {
        UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: letter)).pdfData { context in
            context.beginPage()
            draw(context.pdfContextBounds)
        }
    }

    /// A PDF whose page carries its words as text, as one saved from a word processor does.
    private func textPDF() throws -> Data {
        try pdf { bounds in
            (self.lecture as NSString).draw(in: bounds.insetBy(dx: 60, dy: 80),
                                            withAttributes: [.font: UIFont.systemFont(ofSize: 16), .foregroundColor: UIColor.black])
        }
    }

    /// A PDF whose page is only a picture of a printed sheet, as a scanner makes: it has no text of its own.
    private func scannedPDF() throws -> Data {
        let sheet = DocumentScan.samples()[0]
        return try pdf { bounds in sheet.draw(in: CGRect(x: 0, y: 0, width: bounds.width, height: bounds.width * sheet.size.height / sheet.size.width)) }
    }

    /// A notebook as an import leaves it: its pages made, none of them read for search yet.
    private func importedNotebook(_ data: Data, title: String, root: StorageRoot) async throws -> (NotebookPackage, [NotebookPage]) {
        let package = NotebookPackage(root: root, id: UUID())
        let file = try await package.writeAsset(data, ext: "pdf")
        let pages = try PDFImport.pages(at: package.assetURL(file), file: file)
        try await package.create(NotebookManifest(id: package.id, title: title, defaults: paper, pages: pages))
        return (package, pages)
    }

    /// Read as the chat reads, from a utility task as the library's reading runs, so a test's higher priority isn't inverted.
    private func passages(_ notebooks: [NotesRetrieval.Notebook], root: StorageRoot, readsUnread: Bool = true,
                          limit: Duration = .seconds(60), indexed: NotesRetrieval.Indexed? = nil) async -> [NotePassage] {
        await withCheckedContinuation { continuation in
            Task.detached(priority: .utility) {
                continuation.resume(returning: await NotesRetrieval.passages(in: notebooks, root: root, readsUnread: readsUnread,
                                                                             readingLimit: limit, indexed: indexed ?? { _, _ in }))
            }
        }
    }

    func testAnImportedPDFsOwnTextIsReadForTheChatEvenBeforeTheLibraryReadIt() async throws {
        let root = temporaryRoot(self)
        let (package, pages) = try await importedNotebook(try textPDF(), title: "Quantum Lectures", root: root)
        let unread = await package.readText(pages[0].id)
        XCTAssertNil(unread, "an import's pages are read for search in the background, later")

        let indexedTexts = Locked<[UUID: String]>([:])
        let found = await passages([(id: package.id, title: "Quantum Lectures", edited: nil)], root: root) { id, text in
            indexedTexts.withLock { $0[id] = text }
        }
        let passage = try XCTUnwrap(found.first, "the PDF page gives a passage")
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(passage.kind, .pdf)
        XCTAssertEqual(passage.source, "imported PDF page")
        XCTAssertEqual(passage.pageID, pages[0].id)
        XCTAssertTrue(passage.text.contains("controlled phase gate"), "read as \(passage.text)")

        let saved = await package.readText(pages[0].id)
        XCTAssertEqual(saved?.hasPrefix(HandwritingIndexer.header(for: pages[0])), true, "what was read is kept, so it isn't read twice")
        XCTAssertTrue(indexedTexts.withLock { $0[package.id] ?? "" }.contains("Hadamard"), "and handed to the library's search index")

        let best = NotesRetrieval.best(found, for: "What did the lecture say about the Hadamard gate?", budget: 6_000)
        XCTAssertEqual(best.first?.pageID, pages[0].id)
    }

    func testAPDFsTextIsGivenWithoutRecognitionWhenItCantBeRead() async throws {
        let root = temporaryRoot(self)
        let (package, pages) = try await importedNotebook(try textPDF(), title: "Lectures", root: root)
        let found = await passages([(id: package.id, title: "Lectures", edited: nil)], root: root, readsUnread: false)
        XCTAssertEqual(found.map(\.kind), [.pdf])
        XCTAssertTrue(found.first?.text.contains("Quantum circuits") == true, "taken straight from the PDF page")
        let saved = await package.readText(pages[0].id)
        XCTAssertNil(saved, "nothing is written when nothing was recognised")
    }

    func testPagesNotReadInTimeGiveTheirPDFTextAndAreReadOnInTheBackground() async throws {
        let root = temporaryRoot(self)
        let (package, pages) = try await importedNotebook(try textPDF(), title: "Lectures", root: root)
        let found = await passages([(id: package.id, title: "Lectures", edited: nil)], root: root, limit: .zero)
        XCTAssertTrue(found.first?.text.contains("Quantum circuits") == true, "the PDF's own text, without waiting for the reading")
        for _ in 0..<200 where await package.readText(pages[0].id) == nil { try await Task.sleep(for: .milliseconds(25)) }
        let saved = await package.readText(pages[0].id)
        XCTAssertEqual(saved?.hasPrefix(HandwritingIndexer.header(for: pages[0])), true, "and the page is read on, for the next question")
    }

    func testAScannedPDFWithNoTextOfItsOwnIsReadByVision() async throws {
        let root = temporaryRoot(self)
        let (package, pages) = try await importedNotebook(try scannedPDF(), title: "Scanned Report", root: root)
        let page = try XCTUnwrap(PDFDocument(url: package.assetURL(XCTUnwrap(pdfFile(of: pages[0]))))?.page(at: 0))
        XCTAssertTrue(PDFText.isPicture(withText: page.string), "the page is a picture with no text layer")

        let skipped = await passages([(id: package.id, title: "Scanned Report", edited: nil)], root: root, readsUnread: false)
        XCTAssertTrue(skipped.isEmpty, "without recognition a scanned page has nothing to give")

        let found = await passages([(id: package.id, title: "Scanned Report", edited: nil)], root: root)
        try XCTSkipIf(found.isEmpty, "text recognition isn't available here")
        XCTAssertEqual(found.first?.kind, .pdf)
        XCTAssertTrue(found.first?.text.localizedCaseInsensitiveContains("revenue grew") == true, "read as \(found.first?.text ?? "")")
    }

    func testTypedTextAPhotoAndPDFPagesAllFeedTheChatInPageOrder() async throws {
        let root = temporaryRoot(self)
        let package = NotebookPackage(root: root, id: UUID())
        let pdfFile = try await package.writeAsset(try textPDF(), ext: "pdf")
        let photo = try await package.writeAsset(XCTUnwrap(DocumentScan.samples()[0].pngData()), ext: "png")
        var typed = paper.newPage()
        let box = TextBox(string: "Shopping list: eggs, flour, quantum dots")
        typed.items = [PageItem(content: .text(box), center: CGPoint(x: 300, y: 200), size: CGSize(width: 300, height: 60))]
        let pdfPage = try PDFImport.pages(at: package.assetURL(pdfFile), file: pdfFile)[0]
        let scan = NotebookPage(background: .image(file: photo), paperColor: .white, size: letter)
        let blank = paper.newPage()
        try await package.create(NotebookManifest(id: package.id, title: "Mixed", defaults: paper, pages: [typed, blank, pdfPage, scan]))

        let found = await passages([(id: package.id, title: "Mixed", edited: nil)], root: root)
        XCTAssertEqual(found.first?.pageIndex, 0)
        XCTAssertEqual(found.first?.kind, .notes)
        XCTAssertTrue(found.first?.text.contains("quantum dots") == true, "the typed text box")
        XCTAssertFalse(found.contains { $0.pageIndex == 1 }, "a blank page gives nothing")
        XCTAssertEqual(found.first { $0.pageIndex == 2 }?.kind, .pdf)
        try XCTSkipIf(found.count < 3, "text recognition isn't available here")
        let read = try XCTUnwrap(found.first { $0.pageIndex == 3 })
        XCTAssertEqual(read.kind, .scan)
        XCTAssertTrue(read.text.localizedCaseInsensitiveContains("costs held"), "read as \(read.text)")
    }

    func testEachPassageTellsTheModelWhatItWasReadFrom() {
        let id = UUID()
        let pdf = NotePassage(notebookID: id, notebookTitle: "Physics", pageID: UUID(), pageIndex: 2, text: "Gauss", kind: .pdf)
        XCTAssertEqual(pdf.place, "Physics, page 3")
        XCTAssertEqual(pdf.source, "imported PDF page")
        var page = paper.newPage()
        XCTAssertEqual(NotesRetrieval.kind(of: page), .notes)
        page.background = .pdf(file: "a.pdf", index: 0)
        XCTAssertEqual(NotesRetrieval.kind(of: page), .pdf)
        page.paperID = "my-paper"
        XCTAssertEqual(NotesRetrieval.kind(of: page), .notes, "the user's own PDF paper is a template, left unread")
    }

    // MARK: Which model answered

    func testTheChatGPTPlansModelAndEffortAreReadFromItsStream() {
        let stream = """
            event: response.created
            data: {"type":"response.created","response":{"id":"r1","model":"gpt-5.2-codex","reasoning":{"effort":"low"}}}

            data: {"type":"response.output_text.delta","delta":"Hello"}

            data: {"type":"response.completed","response":{"id":"r1","model":"gpt-5.2-codex-2026-01","reasoning":{"effort":"low","summary":null}}}
            """
        let said = DeepThinker.chatGPTModel(ofStream: stream)
        XCTAssertEqual(said.model, "gpt-5.2-codex-2026-01", "the completed response names the release that answered")
        XCTAssertEqual(said.effort, "low")
        XCTAssertNil(DeepThinker.chatGPTModel(ofStream: "data: {\"type\":\"response.output_text.delta\",\"delta\":\"x\"}").model)
    }

    func testAskYourNotesAndThinkHarderAskTheirPinnedModels() {
        XCTAssertEqual(ChatGPTPin.notes, ChatGPTPin(model: "gpt-6-luna", effort: "medium"))
        XCTAssertEqual(ChatGPTPin.thinkHarder, ChatGPTPin(model: "gpt-6.2-sol", effort: "high"))
        let notes = AIClient.chatGPTRequest(.notes, system: "", messages: [AIMessage(role: .user, text: "Hi")])
        XCTAssertEqual(notes["model"]?.stringValue, "gpt-6-luna")
        XCTAssertEqual(notes["reasoning"]?["effort"]?.stringValue, "medium")
        let harder = DeepThinker.chatGPTRequest(question: "Why?", context: "", pictures: [], seen: "")
        XCTAssertEqual(harder["model"]?.stringValue, "gpt-6.2-sol")
        XCTAssertEqual(harder["reasoning"]?["effort"]?.stringValue, "high")
        // Maths to TeX goes through the same client as Ask Your Notes, so it asks the same model.
        XCTAssertEqual(AIClient(.chatGPT).model, "gpt-6-luna")
        XCTAssertEqual(AIClient(.chatGPT).label, "ChatGPT Plan · gpt-6-luna")
    }

    func testThePlansModelAndEffortCanBeChosenForEachUse() {
        let defaults = UserDefaults.standard
        defer { for use in ChatGPTPin.Use.allCases { defaults.removeObject(forKey: use.modelKey); defaults.removeObject(forKey: use.effortKey) } }
        defaults.set("gpt-6.2-sol", forKey: ChatGPTPin.Use.notes.modelKey)
        defaults.set("low", forKey: ChatGPTPin.Use.notes.effortKey)
        XCTAssertEqual(ChatGPTPin.notes, ChatGPTPin(model: "gpt-6.2-sol", effort: "low"))
        XCTAssertEqual(AIClient(.chatGPT).model, "gpt-6.2-sol", "Ask Your Notes and Maths to TeX ask the model chosen")
        XCTAssertEqual(ChatGPTPin.thinkHarder, ChatGPTPin(model: "gpt-6.2-sol", effort: "high"), "Think Harder keeps its own")
        defaults.set("  ", forKey: ChatGPTPin.Use.notes.modelKey)
        XCTAssertEqual(ChatGPTPin.notes.model, "gpt-6-luna", "a blank name falls back to the standard model")

        let offered = ChatGPTPin.offered(in: codexModels)
        XCTAssertEqual(offered.map(\.slug), ["gpt-6.2-sol", "gpt-6-luna"], "in the list's order, the hidden one left out")
        XCTAssertEqual(offered.last?.efforts, ["low", "medium", "high", "xhigh", "max"])
    }

    /// Codex's list as it read on 2026-12-04, cut down: Sol before Luna, a hidden model, and Luna without "ultra".
    private let codexModels: [JSONValue] = [
        .object(["slug": .string("gpt-6.2-sol"), "priority": .number(1), "visibility": .string("list"),
                 "supported_reasoning_levels": .array(["low", "medium", "high", "xhigh", "max", "ultra"].map { .object(["effort": .string($0)]) })]),
        .object(["slug": .string("gpt-reserve"), "priority": .number(4), "visibility": .string("hide")]),
        .object(["slug": .string("gpt-6-luna"), "priority": .number(8), "visibility": .string("list"),
                 "supported_reasoning_levels": .array(["low", "medium", "high", "xhigh", "max"].map { .object(["effort": .string($0)]) })]),
    ]

    func testAPinnedModelThePlanDoesntListFailsWithItsNameInsteadOfAnother() {
        XCTAssertNil(ChatGPTPin.notes.problem(in: codexModels))
        XCTAssertNil(ChatGPTPin.thinkHarder.problem(in: codexModels))
        XCTAssertEqual(ChatGPTPin.notes.problem(in: codexModels.filter { $0["slug"]?.stringValue != "gpt-6-luna" }), "gpt-6-luna isn't among the models your ChatGPT plan offers, so it wasn't asked.")
        XCTAssertNotNil(ChatGPTPin.thinkHarder.problem(in: []), "an empty list is not a reason to ask another model")
        XCTAssertEqual(ChatGPTPin(model: "gpt-6-luna", effort: "ultra").problem(in: codexModels),
                       "gpt-6-luna doesn't offer ultra reasoning on your ChatGPT plan, so it wasn't asked.")
        XCTAssertEqual(ChatGPTPin.thinkHarder.refusal("Unsupported model", status: 400),
                       "ChatGPT turned down gpt-6.2-sol at high reasoning: Unsupported model")
        XCTAssertTrue(ChatGPTPin.notes.refusal("slow down", status: 429).contains("limit is reached for gpt-6-luna"))
    }

    func testEachProviderSaysHowHardItsModelReasons() {
        XCTAssertEqual(AIClient(.chatGPT, model: "").reasoning, "medium reasoning")
        XCTAssertEqual(AIClient(.gemini, model: "gemini-flash-latest").reasoning, "default thinking")
        XCTAssertEqual(AIClient(.openAI, model: "gpt-5").reasoning, "default reasoning")
        XCTAssertEqual(AIClient(.openAI, model: "o4-mini").reasoning, "default reasoning")
        XCTAssertNil(AIClient(.openAI, model: "gpt-4.1").reasoning, "not a reasoning model")
        XCTAssertNil(AIClient(.anthropic, model: "claude-sonnet-5-5").reasoning, "asked without extended thinking")
        XCTAssertEqual(AIClient.label(.chatGPT, model: "gpt-5.2-codex"), "ChatGPT Plan · gpt-5.2-codex")
        XCTAssertEqual(AIClient.label(.gemini, model: "models/gemini-3-flash"), "Gemini · gemini-3-flash")
        XCTAssertEqual(AIClient.label(.onDevice, model: ""), "On This iPad")
    }

    func testHomesCardsShareTheirRowsEvenly() {
        XCTAssertEqual(HomeActions.columns(for: 7, width: 1000, minimum: 128), 7, "one row where they fit")
        XCTAssertEqual(HomeActions.columns(for: 7, width: 800, minimum: 128), 4, "four and three, not five and two")
        XCTAssertEqual(HomeActions.columns(for: 6, width: 800, minimum: 128), 3, "three and three, not five and one")
        XCTAssertEqual(HomeActions.columns(for: 6, width: 450, minimum: 128), 3)
        XCTAssertEqual(HomeActions.columns(for: 7, width: 300, minimum: 128), 2)
        XCTAssertEqual(HomeActions.columns(for: 7, width: 0, minimum: 128), 1, "before it is measured")
    }

    private func pdfFile(of page: NotebookPage) -> String? {
        if case .pdf(let file, _) = page.background { return file }
        return nil
    }
}

/// A value several tasks write to, one at a time.
private final class Locked<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()
    init(_ value: Value) { self.value = value }
    func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
