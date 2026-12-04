import Foundation
import Observation

/// A page's words, or a recording's, as read for search: what a chat about the notes is answered from.
struct NotePassage: Sendable, Hashable, Identifiable {
    let notebookID: UUID
    let notebookTitle: String
    let pageID: UUID
    let pageIndex: Int
    let text: String
    /// Set when the words are what was said in a recording.
    var recording: String?
    var edited: Date?

    var id: String { "\(notebookID)-\(pageID)-\(recording ?? "")" }

    var place: String {
        recording.map { String(localized: "\(notebookTitle), recording \($0)") } ?? String(localized: "\(notebookTitle), page \(pageIndex + 1)")
    }
}

/// Finds the passages that bear on a question: each word of the question is weighed by how rare it is across the notes
/// (BM25), with plural and -ing endings taken off, so the pages that use the question's own words come first.
enum NotesRetrieval {
    /// Reads every page's words from the notebooks given, in their order. Locked notebooks are given only once unlocked.
    static func passages(in notebooks: [(id: UUID, title: String, edited: Date?)], root: StorageRoot) async -> [NotePassage] {
        var passages: [NotePassage] = []
        for notebook in notebooks {
            if Task.isCancelled { break }
            let package = NotebookPackage(root: root, id: notebook.id)
            guard let manifest = try? await package.readManifest().manifest else { continue }
            for (index, page) in manifest.pages.enumerated() {
                guard let text = await package.readText(page.id) else { continue }
                let body = StudyGuide.body(ofPageText: text).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !body.isEmpty else { continue }
                passages.append(NotePassage(notebookID: notebook.id, notebookTitle: notebook.title, pageID: page.id, pageIndex: index,
                                            text: body, edited: notebook.edited))
            }
            for recording in manifest.recordings where recording.transcriptFile != nil {
                let pages = manifest.pages
                let index = recording.inkedPages?.compactMap { id in pages.firstIndex { $0.id == id } }.min() ?? 0
                guard pages.indices.contains(index),
                      let text = try? String(contentsOf: package.transcriptTextURL(recording.id), encoding: .utf8),
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                passages.append(NotePassage(notebookID: notebook.id, notebookTitle: notebook.title, pageID: pages[index].id, pageIndex: index,
                                            text: text, recording: recording.name, edited: notebook.edited))
            }
        }
        return passages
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
    /// is cut to the part about the question. With nothing in the notes matching, the first passages are given instead,
    /// so a question like "what did I write lately?" still has notes to go on.
    static func best(_ passages: [NotePassage], for question: String, budget: Int) -> [NotePassage] {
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
        let order = matching.isEmpty ? scored.map(\.index) : matching.map(\.index)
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
        var model = ""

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
    mention the misreadings), typed text, and transcripts of recordings. Answer from those passages, and cite each one you use \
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
    var provider: AIProvider = AISettings.chatProvider

    @ObservationIgnored private let notebooks: [(id: UUID, title: String, edited: Date?)]
    @ObservationIgnored private let root: StorageRoot
    @ObservationIgnored private var passages: [NotePassage]?
    @ObservationIgnored private var asking: Task<Void, Never>?

    /// `scope` names what is asked about, such as "All Notebooks" or a notebook's title.
    init(scope: String, notebooks: [(id: UUID, title: String, edited: Date?)], root: StorageRoot) {
        self.scope = scope
        self.notebooks = notebooks
        self.root = root
    }

    /// The providers that can answer now, the chosen one first.
    var providers: [AIProvider] {
        AIProvider.allCases.filter { $0.isConfigured || $0 == provider }
    }

    /// How many characters of notes go with a question: the model on the device takes in far less.
    private var budget: Int { provider == .onDevice ? 6_000 : 36_000 }

    func load() async {
        guard passages == nil else { return }
        isReading = true
        let read = await NotesRetrieval.passages(in: notebooks, root: root)
        passages = read
        passageCount = read.count
        isReading = false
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
            let all = self.passages ?? []
            // A follow-up such as "and why?" is looked up with the question before it.
            let earlier = index > 0 ? self.turns[index - 1].question : ""
            let sources = NotesRetrieval.best(all, for: question + " " + earlier, budget: self.budget)
            let client = AIClient(self.provider)
            self.turns[index].sources = sources
            self.turns[index].model = client.label
            do {
                let answer = try await client.reply(system: Self.instructions, messages: self.messages(upTo: index), maxTokens: 4096)
                guard !Task.isCancelled, self.turns.indices.contains(index) else { return }
                self.turns[index].answer = answer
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
        let notes = turn.sources.isEmpty ? "(Nothing has been read from these notes yet.)"
            : turn.sources.enumerated().map { number, passage in
                let when = passage.edited.map { ", last edited \($0.formatted(date: .abbreviated, time: .omitted))" } ?? ""
                return "[\(number + 1)] \(passage.place)\(when):\n\(passage.text)"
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
