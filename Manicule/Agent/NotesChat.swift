import Foundation
import Observation
import PDFKit

/// A page's words, or a recording's, as read for search: what a chat about the notes is answered from.
struct NotePassage: Sendable, Hashable, Identifiable {
    /// What the words were read from, so the model knows how far to trust their spelling and order.
    enum Kind: String, Sendable, Hashable {
        /// Handwriting, typed text and pictures on the notebook's own paper.
        case notes
        /// A page of an imported PDF: its own text, or what was read off a scanned page, with any writing on it.
        case pdf
        /// A scanned sheet or a photo.
        case scan
        case recording
    }

    let notebookID: UUID
    let notebookTitle: String
    let pageID: UUID
    let pageIndex: Int
    let text: String
    /// Set when the words are what was said in a recording.
    var recording: String?
    var edited: Date?
    var kind: Kind = .notes

    var id: String { "\(notebookID)-\(pageID)-\(recording ?? "")" }

    var place: String {
        recording.map { String(localized: "\(notebookTitle), recording \($0)") } ?? String(localized: "\(notebookTitle), page \(pageIndex + 1)")
    }

    /// How the model is told what the words were read from.
    var source: String {
        switch kind {
        case .notes: "handwritten or typed notes"
        case .pdf: "imported PDF page"
        case .scan: "scanned page or photo"
        case .recording: "recording transcript"
        }
    }
}

/// Resumes a continuation the first time it is asked to, of however many.
private final class ResumeOnce: @unchecked Sendable {
    private var continuation: CheckedContinuation<Void, Never>?
    private let lock = NSLock()

    init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }

    func resume() {
        lock.lock()
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume()
    }
}

/// Finds the passages that bear on a question: each word of the question is weighed by how rare it is across the notes
/// (BM25), with plural and -ing endings taken off, so the pages that use the question's own words come first.
enum NotesRetrieval {
    typealias Notebook = (id: UUID, title: String, edited: Date?)
    /// Pages read so far, of how many were waiting to be read.
    typealias Reading = @Sendable (_ done: Int, _ of: Int) async -> Void
    /// A notebook whose pages were read here, with its whole search text, for the library's index.
    typealias Indexed = @Sendable (_ notebook: UUID, _ text: String) async -> Void

    /// Reads every page's words from the notebooks given, in their order. Locked notebooks are given only once unlocked.
    ///
    /// Words are read for search in the background, after a page is written on or a PDF comes in; a page that was never
    /// read, or has changed since, is read here first: handwriting, typed text and pictures, a PDF page's own text, and
    /// what Vision reads off a scanned PDF page or a photo. With `readsUnread` off, or where recognition fails, a page
    /// still gives its typed text and its PDF text.
    /// Reading waits at most `readingLimit` before the passages are given; what isn't read by then goes on being read
    /// in the background, for the next question, and gives its PDF and typed text meanwhile.
    static func passages(in notebooks: [Notebook], root: StorageRoot, readsUnread: Bool = true, readingLimit: Duration = .seconds(15),
                         reading: @escaping Reading = { _, _ in }, indexed: @escaping Indexed = { _, _ in }) async -> [NotePassage] {
        struct Found { let notebook: Notebook; let package: NotebookPackage; let manifest: NotebookManifest; var texts: [UUID: String]; var unread: [NotebookPage] }
        var found: [Found] = []
        for notebook in notebooks {
            if Task.isCancelled { return [] }
            let package = NotebookPackage(root: root, id: notebook.id)
            guard let manifest = try? await package.readManifest().manifest else { continue }
            var texts: [UUID: String] = [:], unread: [NotebookPage] = []
            for page in manifest.pages {
                let text = await package.readText(page.id)
                texts[page.id] = text
                if !HandwritingIndexer.isRead(page, text: text) { unread.append(page) }
            }
            found.append(Found(notebook: notebook, package: package, manifest: manifest, texts: texts, unread: unread))
        }
        let total = found.reduce(0) { $0 + $1.unread.count }
        if readsUnread, total > 0 {
            let jobs = found.filter { !$0.unread.isEmpty }
                .map { (notebook: $0.notebook.id, job: HandwritingIndexer.Job(package: $0.package, pages: $0.unread)) }
            await reading(0, total)
            // Recognition runs at utility priority, apart from this task: awaited from a higher priority it would be a
            // priority inversion, and it goes on past the limit.
            let work = Task.detached(priority: .utility) {
                var done = 0
                for item in jobs {
                    if Task.isCancelled { break }
                    let before = done, count = item.job.pages.count
                    let text = await HandwritingIndexer.shared.index(item.job) { fraction in
                        await reading(before + Int((fraction * Double(count)).rounded(.down)), total)
                    }
                    done += count
                    await reading(done, total)
                    await indexed(item.notebook, text)
                }
            }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let once = ResumeOnce(continuation)
                Task.detached(priority: .utility) { await work.value; once.resume() }
                Task.detached { try? await Task.sleep(for: readingLimit); once.resume() }
            }
            for index in found.indices {
                for page in found[index].unread { found[index].texts[page.id] = await found[index].package.readText(page.id) }
            }
        }

        var passages: [NotePassage] = []
        for item in found {
            let notebook = item.notebook, pages = item.manifest.pages
            var pdfs: [String: PDFDocument] = [:]
            for (index, page) in pages.enumerated() {
                var body = item.texts[page.id].map(StudyGuide.body(ofPageText:))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if body.isEmpty, !HandwritingIndexer.isRead(page, text: item.texts[page.id]) {
                    body = unreadWords(of: page, in: item.package, pdfs: &pdfs)
                }
                guard !body.isEmpty else { continue }
                passages.append(NotePassage(notebookID: notebook.id, notebookTitle: notebook.title, pageID: page.id, pageIndex: index,
                                            text: body, edited: notebook.edited, kind: kind(of: page)))
            }
            for recording in item.manifest.recordings where recording.transcriptFile != nil {
                let index = recording.inkedPages?.compactMap { id in pages.firstIndex { $0.id == id } }.min() ?? 0
                guard pages.indices.contains(index),
                      let text = try? String(contentsOf: item.package.transcriptTextURL(recording.id), encoding: .utf8),
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                passages.append(NotePassage(notebookID: notebook.id, notebookTitle: notebook.title, pageID: pages[index].id, pageIndex: index,
                                            text: text, recording: recording.name, edited: notebook.edited, kind: .recording))
            }
        }
        return passages
    }

    static func kind(of page: NotebookPage) -> NotePassage.Kind {
        page.hasPDFText ? .pdf : page.hasPicture ? .scan : .notes
    }

    /// What can be had from a page without recognising anything: a PDF page's own text and the page's typed text.
    static func unreadWords(of page: NotebookPage, in package: NotebookPackage, pdfs: inout [String: PDFDocument]) -> String {
        var parts: [String] = []
        if page.hasPDFText, case .pdf(let file, let index) = page.background {
            if pdfs[file] == nil { pdfs[file] = PDFDocument(url: package.assetURL(file)) }
            if let text = pdfs[file]?.page(at: index)?.string, !PDFText.isPicture(withText: text) { parts.append(text) }
        }
        if !page.typedText.isEmpty { parts.append(page.typedText) }
        return parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static let stopWords: Set<String> = [
        "a", "an", "and", "are", "as", "at", "be", "by", "can", "did", "do", "does", "for", "from", "had", "has", "have", "how",
        "i", "in", "is", "it", "its", "me", "my", "of", "on", "or", "so", "that", "the", "their", "them", "then", "there", "these",
        "this", "to", "was", "we", "were", "what", "when", "where", "which", "who", "why", "will", "with", "you", "your",
        "about", "all", "any", "notes", "note", "page", "pages", "tell", "explain", "write", "wrote", "say", "said", "der", "die",
        "das", "und", "ist", "ein", "eine", "le", "la", "les", "de", "et", "el", "los", "y",
    ]

    /// The words of a text, folded to lower case without accents, endings taken off, short and common words left out.
    static func terms(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { ($0.count > 1 || $0.first?.isNumber == true) && !stopWords.contains($0) }
            .map(stem)
    }

    static func stem(_ word: String) -> String {
        guard word.count > 4 else { return word }
        for ending in ["ings", "ing", "ies", "es", "ed", "s"] where word.hasSuffix(ending) && word.count - ending.count >= 3 {
            return String(word.dropLast(ending.count)) + (ending == "ies" ? "y" : "")
        }
        return word
    }

    /// The passages that bear on `question`, best first, until `budget` characters of them are taken. Each long passage
    /// is cut to the part about the question. With nothing in the notes matching, the first passages are given instead
    /// only when asking `broadly` (about one notebook), so a question like "what did I write lately?" still has notes to
    /// go on; across the library a question that matches nothing sends nothing, rather than notes it isn't about.
    static func best(_ passages: [NotePassage], for question: String, budget: Int, broadly: Bool = true) -> [NotePassage] {
        let asked = Array(Set(terms(question)))
        let documents = passages.map { terms($0.text) }
        let count = Double(max(documents.count, 1))
        let average = max(Double(documents.reduce(0) { $0 + $1.count }) / count, 1)
        var frequency: [String: Int] = [:]
        for words in documents { for word in Set(words) where asked.contains(word) { frequency[word, default: 0] += 1 } }
        let scored: [(index: Int, score: Double)] = documents.enumerated().map { index, words in
            guard !asked.isEmpty else { return (index, 0) }
            var counts: [String: Int] = [:]
            for word in words where asked.contains(word) { counts[word, default: 0] += 1 }
            let length = Double(words.count)
            let score = counts.reduce(0.0) { total, entry in
                let df = Double(frequency[entry.key] ?? 0)
                let idf = log(1 + (count - df + 0.5) / (df + 0.5))
                let tf = Double(entry.value)
                return total + idf * tf * 2.2 / (tf + 1.2 * (0.25 + 0.75 * length / average))
            }
            // A notebook named for the question counts too.
            let title = Set(terms(passages[index].notebookTitle))
            return (index, score + Double(asked.filter(title.contains).count) * 0.8)
        }
        let matching = scored.filter { $0.score > 0 }.sorted { $0.score > $1.score }
        let order = matching.isEmpty ? (broadly ? scored.map(\.index) : []) : matching.map(\.index)
        var taken: [NotePassage] = [], used = 0
        for index in order {
            var passage = passages[index]
            let room = budget - used
            guard room > 200 else { break }
            let limit = min(room, max(budget / 4, 1_200))
            if passage.text.count > limit {
                passage = NotePassage(notebookID: passage.notebookID, notebookTitle: passage.notebookTitle, pageID: passage.pageID,
                                      pageIndex: passage.pageIndex, text: excerpt(passage.text, around: asked, limit: limit),
                                      recording: passage.recording, edited: passage.edited)
            }
            taken.append(passage)
            used += passage.text.count + 80
            if taken.count >= 24 { break }
        }
        return taken
    }

    /// About `limit` characters of a long text, from where the question's words gather most.
    static func excerpt(_ text: String, around words: [String], limit: Int) -> String {
        let characters = Array(text)
        guard characters.count > limit else { return text }
        let window = limit, step = max(window / 4, 50)
        var bestStart = 0, bestScore = -1
        var start = 0
        while start < characters.count {
            let piece = String(characters[start..<min(start + window, characters.count)])
            let found = Set(terms(piece))
            let score = words.filter(found.contains).count
            if score > bestScore { bestScore = score; bestStart = start }
            if start + window >= characters.count { break }
            start += step
        }
        let piece = String(characters[bestStart..<min(bestStart + window, characters.count)])
        return (bestStart > 0 ? "…" : "") + piece + (bestStart + window < characters.count ? "…" : "")
    }

    /// The numbers of the sources an answer cites, as in "[2]" or "[1, 3]", in the order first cited.
    static func cited(in answer: String) -> [Int] {
        var numbers: [Int] = []
        let pattern = try! NSRegularExpression(pattern: #"\[(\d+(?:\s*[,–-]\s*\d+)*)\]"#)
        for match in pattern.matches(in: answer, range: NSRange(answer.startIndex..., in: answer)) {
            guard let range = Range(match.range(at: 1), in: answer) else { continue }
            for part in answer[range].split(separator: ",") {
                let ends = part.split(whereSeparator: { $0 == "-" || $0 == "–" }).compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                let span = ends.count == 2 && ends[0] <= ends[1] && ends[1] - ends[0] < 20 ? Array(ends[0]...ends[1]) : ends
                for number in span where !numbers.contains(number) { numbers.append(number) }
            }
        }
        return numbers
    }
}

/// One conversation about the notes: questions, answers with the passages they were given, and which provider answers.
@MainActor
@Observable
final class NotesChat {
    struct Turn: Identifiable, Hashable {
        let id = UUID()
        let question: String
        var answer: String?
        var failure: String?
        /// The passages the answer was given, numbered from 1 in the order here.
        var sources: [NotePassage] = []
        /// The provider and model that answered, such as "ChatGPT Plan · gpt-5.2-codex"; before the answer, the one asked.
        var model = ""
        /// How hard the model was asked to reason, such as "low reasoning", where it reasons.
        var reasoning: String?
        /// Pages not yet read when the answer was asked for, which it couldn't use.
        var unread = 0

        /// The sources the answer cites, or the first few if it cites none.
        var shownSources: [(number: Int, passage: NotePassage)] {
            let numbered = sources.enumerated().map { ($0.offset + 1, $0.element) }
            guard let answer else { return [] }
            let cited = NotesRetrieval.cited(in: answer)
            let picked = cited.isEmpty ? Array(numbered.prefix(3)) : numbered.filter { cited.contains($0.0) }
            return picked.map { (number: $0.0, passage: $0.1) }
        }
    }

    static let instructions = """
    You answer questions about the user's own notes. With each question come numbered passages from the notes: words read \
    from handwriting by a machine (so a word may be misread, or lines may be out of order; take the sense that fits and don't \
    mention the misreadings), typed text, the text of imported PDFs or what was read off scanned ones, and transcripts of \
    recordings; each passage says which it is. Answer from those passages, and cite each one you use \
    by its number in square brackets, like [2] or [1, 3], right after what it supports. If the passages don't answer the \
    question, say so plainly; you may then add what you know yourself, saying that it isn't from the notes. Write in the \
    language of the question. Be concise. Plain text: short paragraphs, or lines starting "- " for lists; no Markdown \
    headings, bold or tables. Write maths in TeX between dollar signs, $…$ inline and $$…$$ on its own line.
    """

    let scope: String
    private(set) var turns: [Turn] = []
    private(set) var isAnswering = false
    private(set) var isReading = false
    private(set) var passageCount = 0
    /// Pages being read before the notes can be asked about, and how many of them are done.
    private(set) var reading: (done: Int, total: Int)?
    /// Pages that weren't read in time for the last reading of the notes, and are being read in the background.
    private(set) var stillReading = 0
    var provider: AIProvider = AISettings.provider(for: .notes)

    @ObservationIgnored private var notebooks: [NotesRetrieval.Notebook]
    @ObservationIgnored private let root: StorageRoot
    @ObservationIgnored private let onIndexed: (@MainActor (UUID, String) -> Void)?
    @ObservationIgnored private var passages: [NotePassage]?
    @ObservationIgnored private var readAt = Date.distantPast
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var asking: Task<Void, Never>?

    /// The notes are read again for a question asked this long after they were last read, as they may have changed.
    static let freshness: TimeInterval = 60

    /// `scope` names what is asked about, such as "All Notebooks" or a notebook's title. `onIndexed` is given the search
    /// text of a notebook whose pages had to be read first, for the library's index.
    init(scope: String, notebooks: [NotesRetrieval.Notebook], root: StorageRoot, onIndexed: (@MainActor (UUID, String) -> Void)? = nil) {
        self.scope = scope
        self.notebooks = notebooks
        self.root = root
        self.onIndexed = onIndexed
    }

    /// The notebooks asked about changed, as the library's do: they are read again before the next question. A notebook
    /// that left (locked or deleted) takes its passages with it, and the conversation from its first use on, since a later
    /// answer may repeat what an earlier one said about it.
    func update(notebooks: [NotesRetrieval.Notebook]) {
        guard notebooks.map(\.id) != self.notebooks.map(\.id) || notebooks.map(\.edited) != self.notebooks.map(\.edited) else { return }
        let gone = Set(self.notebooks.map(\.id)).subtracting(notebooks.map(\.id))
        self.notebooks = notebooks
        readAt = .distantPast
        guard !gone.isEmpty else { return }
        passages = passages?.filter { !gone.contains($0.notebookID) }
        passageCount = passages?.count ?? 0
        if let first = turns.firstIndex(where: { $0.sources.contains { gone.contains($0.notebookID) } }) {
            if isAnswering {
                asking?.cancel()
                asking = nil
                isAnswering = false
            }
            turns.removeSubrange(first...)
        }
    }

    /// The providers that can answer now, the chosen one first.
    var providers: [AIProvider] {
        AIProvider.offered.filter { $0.isConfigured || $0 == provider }
    }

    /// How many characters of notes go with a question: the model on the device takes in far less.
    private var budget: Int { provider == .onDevice ? 6_000 : 36_000 }

    /// Reads the notes, unless they were read a moment ago. Pages never read for search are read now, PDFs included.
    func load() async {
        if let loading { return await loading.value }
        guard passages == nil || Date.now.timeIntervalSince(readAt) > Self.freshness else { return }
        let task = Task { [notebooks, root, onIndexed] in
            isReading = true
            stillReading = 0
            let read = await NotesRetrieval.passages(in: notebooks, root: root, reading: { done, total in
                await MainActor.run {
                    // After the limit the reading goes on in the background, for the next question.
                    if self.isReading { self.reading = (done, total) } else { self.stillReading = total - done }
                }
            }, indexed: { id, text in
                await MainActor.run { onIndexed?(id, text) }
            })
            if !Task.isCancelled {
                passages = read
                passageCount = read.count
                // Read again at the next question while pages are left, so what has been read since is used.
                readAt = reading.map { $0.done < $0.total } == true ? .distantPast : .now
            }
            stillReading = reading.map { $0.total - $0.done } ?? 0
            reading = nil
            isReading = false
        }
        loading = task
        await task.value
        loading = nil
    }

    func ask(_ question: String) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !isAnswering else { return }
        turns.append(Turn(question: question))
        let index = turns.count - 1
        isAnswering = true
        asking = Task { [weak self] in
            guard let self else { return }
            await self.load()
            // New Chat, or a notebook locked while the notes were read, may have taken this turn away meanwhile.
            guard !Task.isCancelled, self.turns.indices.contains(index), self.turns[index].question == question else { return }
            // Only notebooks still asked about: one locked while its pages were read is left out.
            let asked = Set(self.notebooks.map(\.id))
            let all = (self.passages ?? []).filter { asked.contains($0.notebookID) }
            // A follow-up such as "and why?" is looked up with the question before it.
            let earlier = index > 0 ? self.turns[index - 1].question : ""
            let sources = NotesRetrieval.best(all, for: question + " " + earlier, budget: self.budget,
                                              broadly: self.notebooks.count <= 1)
            let client = AIClient(self.provider, use: .notes)
            self.turns[index].sources = sources
            self.turns[index].unread = self.stillReading
            self.turns[index].model = client.label
            self.turns[index].reasoning = client.reasoning
            do {
                let answer = try await client.answer(system: Self.instructions, messages: self.messages(upTo: index), maxTokens: 4096)
                guard !Task.isCancelled, self.turns.indices.contains(index) else { return }
                self.turns[index].answer = answer.text
                self.turns[index].model = AIClient.label(client.provider, model: answer.model)
                self.turns[index].reasoning = answer.reasoning
            } catch {
                guard !Task.isCancelled, self.turns.indices.contains(index) else { return }
                self.turns[index].failure = error.localizedDescription
            }
            self.isAnswering = false
        }
    }

    /// The conversation as the model is given it: earlier questions and answers as they were, and the newest question
    /// with its passages.
    private func messages(upTo index: Int) -> [AIMessage] {
        var messages: [AIMessage] = []
        for turn in turns[..<index] {
            guard let answer = turn.answer else { continue }
            messages.append(AIMessage(role: .user, text: turn.question))
            messages.append(AIMessage(role: .assistant, text: answer))
        }
        let turn = turns[index]
        let notes = turn.sources.isEmpty
            ? (passageCount > 0 ? "(No passage in these notes uses the question's words, so none is given. Say so, and suggest naming the notebook or using words from the notes.)"
                                : "(Nothing has been read from these notes yet.)")
            : turn.sources.enumerated().map { number, passage in
                let when = passage.edited.map { "; last edited \($0.formatted(date: .abbreviated, time: .omitted))" } ?? ""
                return "[\(number + 1)] \(passage.place) (\(passage.source)\(when)):\n\(passage.text)"
            }.joined(separator: "\n\n")
        messages.append(AIMessage(role: .user, text: "Passages from my notes (\(scope)):\n\n\(notes)\n\nMy question: \(turn.question)"))
        return messages
    }

    func stop() {
        asking?.cancel()
        asking = nil
        if isAnswering, let last = turns.indices.last, turns[last].answer == nil, turns[last].failure == nil {
            turns[last].failure = String(localized: "Stopped.")
        }
        isAnswering = false
    }

    func clear() {
        stop()
        turns = []
    }
}

/// A chat to show in a sheet.
struct NotesChatTarget: Identifiable {
    let id = UUID()
    let chat: NotesChat
}
