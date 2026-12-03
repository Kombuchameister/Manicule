import UIKit
import PencilKit
import AVFoundation

/// A spoken session with the Gemini Live tutor about the open notebook. It sees still pictures of the page, never a
/// stream: when a session starts, when the student starts talking, when it asks to look, and while watching, when the
/// writing settles. It draws on the agent layer, which the student keeps or dismisses.
@MainActor
@Observable
final class TutorSession: AudioSessionUser {
    enum State: Equatable {
        case off, connecting, listening, speaking
        case failed(String)
    }

    enum Speaker { case student, tutor, note }

    struct Line: Identifiable {
        let id = UUID()
        let speaker: Speaker
        var text: String
        let time: Date
    }

    /// The part of a page the tutor was last shown, in page points. Its tools place marks in this picture's terms.
    private struct Frame {
        let pageID: UUID
        let rect: CGRect
    }

    private(set) var state = State.off
    private(set) var lines: [Line] = []
    var isMuted = false { didSet { audio?.isMuted = isMuted } }
    /// Sends a new picture whenever the writing on the page settles, so the tutor can follow along.
    var watchesWriting = false { didSet { if watchesWriting != oldValue { watchChanged() } } }
    @ObservationIgnored private var isKeeping = false
    /// How loud the microphone is, 0 to 1, so the student can see they are heard.
    private(set) var micLevel: Float = 0
    /// A short word on the bar about something just done, like showing the page.
    private(set) var notice: String?

    var isActive: Bool {
        switch state {
        case .connecting, .listening, .speaking: true
        case .off, .failed: false
        }
    }

    /// What the tutor said last, for the caption, without the markup its transcript sometimes carries.
    var caption: String? { lines.last { $0.speaker == .tutor }.map { Self.spoken($0.text) } }

    /// What the student is saying, while they are the last to speak.
    var studentCaption: String? {
        guard let last = lines.last, last.speaker == .student else { return nil }
        return last.text
    }

    static func spoken(_ text: String) -> String {
        text.replacingOccurrences(of: "<[^>]{0,40}>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "(^|\\s)#{1,6}\\s", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\*{1,2}", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\s{2,}", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @ObservationIgnored private unowned let editor: EditorSession
    @ObservationIgnored private var client: GeminiLiveClient?
    @ObservationIgnored private var audio: TutorAudio?
    @ObservationIgnored private var frame: Frame?
    @ObservationIgnored private var sentKey: String?
    @ObservationIgnored private var resumeHandle: String?
    @ObservationIgnored private var startedAt: Date?
    @ObservationIgnored private var studentTalking = false
    @ObservationIgnored private var thinks = false
    @ObservationIgnored private var reconnects = 0
    @ObservationIgnored private var watcher: Task<Void, Never>?
    @ObservationIgnored private var speakingCheck: Task<Void, Never>?
    @ObservationIgnored private var noticeFade: Task<Void, Never>?
    @ObservationIgnored private var audioThisTurn = 0

    init(editor: EditorSession) {
        self.editor = editor
    }

    private var layer: AgentLayer { editor.agentLayer }
    private var document: NotebookDocument { editor.document }

    // MARK: Starting and stopping

    func toggle() {
        if isActive { stop() } else { Task { await start() } }
    }

    func start() async {
        guard !isActive else { return }
        guard let key = TutorKey.read() else { return fail(TutorError.noKey.localizedDescription) }
        guard await AVAudioApplicationPermission.request() else { return fail(TutorError.microphoneDenied.localizedDescription) }
        state = .connecting
        do {
            guard try await AudioSessionOwner.shared.claimConversation(for: self) else {
                return fail(String(localized: "Stop the recording first."))
            }
        } catch {
            return fail(error.localizedDescription)
        }
        lines = []
        startedAt = .now
        resumeHandle = nil
        reconnects = 0
        sentKey = nil
        frame = nil
        connect(key: key)
    }

    func stop() {
        guard state != .off else { return }
        let wasActive = isActive
        watcher?.cancel()
        watcher = nil
        speakingCheck?.cancel()
        speakingCheck = nil
        watchesWriting = false
        if let stats = audio?.currentStats {
            TutorLog.write("Session ended. Mic chunks sent \(stats.chunksSent), tutor buffers queued \(stats.buffersQueued), played \(stats.buffersPlayed), engine rebuilds \(stats.rebuilds)\(stats.lastProblem.map { ", last problem: \($0)" } ?? "").")
        }
        micLevel = 0
        client?.onEvent = nil
        client?.close()
        client = nil
        audio?.stop()
        audio = nil
        AudioSessionOwner.shared.releaseConversation(by: self)
        state = .off
        if wasActive { saveTranscript() }
    }

    func giveWayToRecording() { stop() }

    /// Puts away the message a session that stopped left on the bar.
    func acknowledgeFailure() {
        if case .failed = state { state = .off }
    }

    private func fail(_ message: String) {
        TutorLog.write("Failed: \(message)")
        let lines = self.lines
        stop()
        self.lines = lines
        state = .failed(message)
    }

    private func connect(key: String) {
        thinks = TutorSettings.thinksHarder
        TutorLog.write("Connecting to \(TutorSettings.model), voice \(TutorSettings.voice), thinking \(thinks ? "low" : "minimal")\(resumeHandle == nil ? "" : ", resuming").")
        let client = GeminiLiveClient(apiKey: key)
        client.onEvent = { [weak self] event in self?.handle(event) }
        self.client = client
        client.connect(setup: setup())
    }

    // MARK: Events

    private func handle(_ event: GeminiLiveClient.Event) {
        switch event {
        case .setupComplete:
            TutorLog.write("Setup complete.")
            reconnects = 0
            if audio == nil { startAudio() }
            if state == .connecting {
                state = .listening
                Task {
                    await sendPicture(force: true)
                    client?.sendText("(The student just started a tutoring session on the page you can see. Greet them in one short sentence.)")
                }
            }
        case .audio(let pcm):
            if audioThisTurn == 0 { TutorLog.write("The tutor's voice is arriving.") }
            audioThisTurn += 1
            speakingCheck?.cancel()
            audio?.play(pcm)
            state = .speaking
        case .studentSaid(let text):
            if !studentTalking {
                studentTalking = true
                Task { await sendPicture(force: false) }
            }
            append(text, by: .student)
        case .tutorSaid(let text):
            append(text, by: .tutor)
        case .interrupted:
            TutorLog.write("The student interrupted.")
            audio?.flush()
            state = .listening
        case .turnComplete:
            TutorLog.write("Turn complete: \(audioThisTurn) pieces of voice\(audio.map { ", engine stats: mic chunks \($0.currentStats.chunksSent), queued \($0.currentStats.buffersQueued), played \($0.currentStats.buffersPlayed)" } ?? "").")
            audioThisTurn = 0
            studentTalking = false
            if audio?.isPlaying != true, isActive {
                state = .listening
            } else {
                checkSpeakingEnds()
            }
        case .toolCalls(let calls):
            TutorLog.write("Tool calls: \(calls.map(\.name).joined(separator: ", ")).")
            Task { await answer(calls) }
        case .toolCancelled:
            break
        case .goAway:
            TutorLog.write("The server is about to close the connection; reconnecting.")
            reconnect()
        case .resumable(let handle):
            resumeHandle = handle
        case .closed(let reason):
            TutorLog.write("Connection closed: \(reason ?? "by the app").")
            guard isActive else { return }
            if resumeHandle != nil, reconnects < 2 {
                reconnect()
            } else {
                fail(reason ?? String(localized: "The connection to Gemini closed."))
            }
        }
    }

    /// A connection lasts about ten minutes; the session carries on over a new one from where it was.
    private func reconnect() {
        guard isActive, let key = TutorKey.read() else { return }
        reconnects += 1
        client?.onEvent = nil
        client?.close()
        connect(key: key)
    }

    private func startAudio() {
        let audio = TutorAudio()
        audio.isMuted = isMuted
        audio.onChunk = { [weak self] chunk in self?.client?.sendAudio(chunk) }
        audio.onLevel = { [weak self] level in
            guard let self else { return }
            // Moves quickly up and slowly down, like a meter.
            self.micLevel = max(level, self.micLevel * 0.6)
        }
        audio.onLog = { TutorLog.write($0) }
        audio.onDrained = { [weak self] in
            guard let self, self.state == .speaking else { return }
            self.state = .listening
        }
        do {
            try audio.start()
            self.audio = audio
        } catch {
            fail(error.localizedDescription)
        }
    }

    private func append(_ text: String, by speaker: Speaker) {
        if let last = lines.indices.last, lines[last].speaker == speaker, speaker != .note {
            lines[last].text += text
        } else {
            lines.append(Line(speaker: speaker, text: text.trimmingCharacters(in: .whitespaces), time: .now))
        }
    }

    // MARK: Pictures of the page

    /// If the player never says it has finished, the bar still goes back to listening once the voice must be over.
    private func checkSpeakingEnds() {
        speakingCheck?.cancel()
        let wait = (audio?.secondsLeft ?? 0) + 1
        speakingCheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self, self.state == .speaking else { return }
            TutorLog.write("The player never reported the end of the voice; back to listening.")
            self.state = .listening
        }
    }

    /// Shows the tutor the page as it is now, and asks it to say what it sees.
    func lookNow() {
        guard isActive else { return }
        show(notice: String(localized: "Showed the tutor the page"))
        Task {
            await sendPicture(force: true)
            client?.sendText("(The student pressed Show the Page. Look at the newest picture and briefly say what you notice, or answer what they just asked about it.)")
        }
    }

    private func show(notice: String) {
        self.notice = notice
        noticeFade?.cancel()
        noticeFade = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    /// Sends what is showing of the current page, unless the tutor has already seen it just so.
    private func sendPicture(force: Bool) async {
        guard let client, let shot = await picture() else { return }
        guard force || shot.key != sentKey else { return }
        sentKey = shot.key
        frame = shot.frame
        TutorLog.write("Sent a picture of the page, \(shot.jpeg.count / 1024) KB.")
        client.sendImage(shot.jpeg)
    }

    private func pictureKey(page: NotebookPage, rect: CGRect, ink: PKDrawing?) -> String {
        let bounds = ink?.bounds.integral ?? .zero
        return "\(page.id)|\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))|\(ink?.strokes.count ?? 0)|\(bounds)|\(page.items.count)"
    }

    private func visible() -> (page: NotebookPage, rect: CGRect)? {
        let index = editor.currentPage
        guard document.pages.indices.contains(index) else { return nil }
        let page = document.pages[index]
        let rect = editor.canvas?.visibleRect(ofPage: index) ?? CGRect(origin: .zero, size: page.size)
        return (page, rect)
    }

    private func picture() async -> (jpeg: Data, frame: Frame, key: String)? {
        guard let (page, rect) = visible() else { return nil }
        let ink = await document.ink(page.id)
        let marks = layer.marks(on: page.id)
        let assets = document.package.assetsDirectory
        let key = pictureKey(page: page, rect: rect, ink: ink)
        let jpeg = await Task.detached(priority: .userInitiated) {
            Self.render(page: page, rect: rect, ink: ink, marks: marks, assets: assets)
        }.value
        guard let jpeg else { return nil }
        return (jpeg, Frame(pageID: page.id, rect: rect), key)
    }

    /// The visible part of the page with the tutor's own marks on it, its long side at most 1024 pixels.
    nonisolated private static func render(page: NotebookPage, rect: CGRect, ink: PKDrawing, marks: [AgentMark], assets: URL) -> Data? {
        guard rect.width > 0, rect.height > 0 else { return nil }
        let fit = min(1024 / max(rect.width, rect.height), 2)
        let whole = PageRenderer.image(of: page, ink: ink, assets: assets, width: page.size.width * fit)
        let size = CGSize(width: (rect.width * fit).rounded(), height: (rect.height * fit).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            let ctx = context.cgContext
            ctx.setFillColor(UIColor.white.cgColor)
            ctx.fill(CGRect(origin: .zero, size: size))
            ctx.scaleBy(x: fit, y: fit)
            ctx.translateBy(x: -rect.minX, y: -rect.minY)
            whole.draw(in: CGRect(origin: .zero, size: page.size))
            for mark in marks { mark.draw(in: ctx, onDark: false) }
        }
        return image.jpegData(compressionQuality: 0.75)
    }

    private func watchChanged() {
        watcher?.cancel()
        watcher = nil
        guard watchesWriting else { return }
        watcher = Task { [weak self] in
            var settled: String?
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, self.isActive, let (page, rect) = self.visible() else { continue }
                let key = self.pictureKey(page: page, rect: rect, ink: self.document.loadedInk(page.id))
                // Sent once it has stayed the same for a beat, so a picture isn't sent in the middle of a word.
                if key == settled, key != self.sentKey {
                    await self.sendPicture(force: false)
                }
                settled = key
            }
        }
    }

    // MARK: Tools

    private func answer(_ calls: [GeminiLiveClient.Call]) async {
        var responses: [(id: String, name: String, response: JSONValue)] = []
        for call in calls {
            let output = await run(call)
            var response: [String: JSONValue] = ["output": output]
            if !thinks, call.name != Tool.look.rawValue { response["scheduling"] = .string("SILENT") }
            responses.append((call.id, call.name, .object(response)))
        }
        client?.sendToolResponses(responses)
    }

    private func run(_ call: GeminiLiveClient.Call) async -> JSONValue {
        guard let tool = Tool(rawValue: call.name) else { return .object(["error": .string("Unknown tool \(call.name)")]) }
        let args = call.args
        if tool == .look {
            await sendPicture(force: true)
            return .string("A new picture of the page was just sent.")
        }
        if frame == nil { await sendPicture(force: true) }
        guard let frame else { return .object(["error": .string("No picture of the page yet.")]) }
        let page = frame.pageID
        func point(_ x: String, _ y: String) -> CGPoint? {
            guard let px = args[x]?.doubleValue, let py = args[y]?.doubleValue else { return nil }
            return CGPoint(x: frame.rect.minX + px / 1000 * frame.rect.width, y: frame.rect.minY + py / 1000 * frame.rect.height)
        }
        func box() -> CGRect? {
            guard let origin = point("x", "y"), let w = args["width"]?.doubleValue, let h = args["height"]?.doubleValue else { return nil }
            return CGRect(x: origin.x, y: origin.y, width: w / 1000 * frame.rect.width, height: h / 1000 * frame.rect.height)
        }
        let shape: AgentMark.Shape?
        switch tool {
        case .look:
            shape = nil
        case .write:
            guard let text = args["text"]?.stringValue, let origin = point("x", "y") else { return Self.badArguments }
            let width = (args["width"]?.doubleValue).map { $0 / 1000 * frame.rect.width } ?? frame.rect.width * 0.4
            let size: CGFloat = switch args["size"]?.stringValue {
            case "small": 14
            case "large": 26
            default: 18
            }
            shape = .text(text, origin: origin, width: max(width, 40), size: size)
        case .arrow, .line:
            guard let from = point("x1", "y1"), let to = point("x2", "y2") else { return Self.badArguments }
            shape = .line(from: from, to: to, arrow: tool == .arrow)
        case .ellipse:
            guard let rect = box() else { return Self.badArguments }
            shape = .ellipse(rect)
        case .rectangle:
            guard let rect = box() else { return Self.badArguments }
            shape = .rectangle(rect)
        case .highlight:
            guard let rect = box() else { return Self.badArguments }
            shape = .highlight(rect)
        case .path:
            let numbers = args["points"]?.arrayValue?.compactMap(\.doubleValue) ?? []
            let points = stride(from: 0, to: numbers.count - 1, by: 2).map {
                CGPoint(x: frame.rect.minX + numbers[$0] / 1000 * frame.rect.width, y: frame.rect.minY + numbers[$0 + 1] / 1000 * frame.rect.height)
            }
            guard points.count > 1 else { return Self.badArguments }
            shape = .path(points)
        case .pointAt:
            guard let at = point("x", "y") else { return Self.badArguments }
            layer.point(at: at, on: page)
            return .string("Pointing.")
        case .erase:
            guard let id = args["id"]?.stringValue else { return Self.badArguments }
            return .string(layer.remove(id) ? "Erased \(id)." : "No mark \(id).")
        case .clear:
            layer.clear()
            return .string("Cleared all your marks.")
        }
        guard let shape else { return Self.badArguments }
        let id = layer.add(shape, on: page)
        append("(\(tool.spoken))", by: .note)
        return .object(["id": .string(id)])
    }

    #if DEBUG
    /// Runs the audio as a session would, without Gemini: a tone in tutor-sized pieces, and the microphone counted.
    func audioSelfTest() async {
        TutorLog.write("Audio self-test starting.")
        guard (try? await AudioSessionOwner.shared.claimConversation(for: self)) == true else {
            return TutorLog.write("Audio self-test: couldn't claim the audio session.")
        }
        let audio = TutorAudio()
        var drained = 0
        audio.onDrained = { drained += 1 }
        audio.onLog = { TutorLog.write($0) }
        do { try audio.start() } catch { return TutorLog.write("Audio self-test: start failed, \(error.localizedDescription)") }
        for piece in 0..<15 {
            var pcm = Data()
            for index in 0..<2_400 {
                let t = Double(piece * 2_400 + index) / 24_000
                var sample = Int16(sin(2 * .pi * 440 * t) * 8_000).littleEndian
                withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0) }
            }
            audio.play(pcm)
            try? await Task.sleep(for: .milliseconds(40))
        }
        try? await Task.sleep(for: .seconds(3))
        let stats = audio.currentStats
        TutorLog.write("Audio self-test: queued \(stats.buffersQueued), played \(stats.buffersPlayed), drained \(drained) time(s), mic chunks \(stats.chunksSent), seconds left \(audio.secondsLeft), rebuilds \(stats.rebuilds), input \(stats.inputFormat), echo cancellation \(stats.voiceProcessing).")
        audio.stop()
        AudioSessionOwner.shared.releaseConversation(by: self)
    }

    /// Puts one of each kind of mark on the page showing, to look at the layer without a connection.
    func showDemoMarks() {
        guard let (page, rect) = visible() else { return }
        func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height) }
        layer.add(.text("Area: $A = \\pi r^2$, so $A \\approx 12.6$", origin: at(0.1, 0.1), width: rect.width * 0.5, size: 18), on: page.id)
        layer.add(.line(from: at(0.15, 0.3), to: at(0.4, 0.22), arrow: true), on: page.id)
        layer.add(.ellipse(CGRect(origin: at(0.5, 0.3), size: CGSize(width: rect.width * 0.25, height: rect.height * 0.06))), on: page.id)
        layer.add(.highlight(CGRect(origin: at(0.1, 0.45), size: CGSize(width: rect.width * 0.4, height: 22))), on: page.id)
        layer.add(.path((0...40).map { at(0.1 + CGFloat($0) * 0.01, 0.65 - 0.1 * sin(CGFloat($0) / 6)) }), on: page.id)
        layer.point(at: at(0.7, 0.6), on: page.id)
    }
    #endif

    private static let badArguments = JSONValue.object(["error": .string("Missing or invalid arguments.")])

    // MARK: Keeping and dismissing

    /// Makes the tutor's marks the student's own: words become text boxes, lines become ink. One undo step.
    func keepMarks() {
        guard !layer.isEmpty, !document.isReadOnly, !isKeeping else { return }
        let kept = layer.marks.filter { !$0.value.isEmpty }
        layer.clear()
        isKeeping = true
        Task {
            defer { isKeeping = false }
            // A page's ink has to be in memory before it can change; a page never written on may not be.
            var inks: [UUID: PKDrawing] = [:]
            for (pageID, marks) in kept where marks.contains(where: { $0.item == nil }) {
                inks[pageID] = await document.ink(pageID)
            }
            let date = Date()
            let name = String(localized: "Keep Tutor's Marks")
            let undo = document.undoManager
            undo.beginUndoGrouping()
            var inkChanges: [UUID: PKDrawing] = [:]
            for (pageID, marks) in kept {
                let items = marks.compactMap(\.item)
                if !items.isEmpty { document.updateItems(onPage: pageID, actionName: name) { $0.append(contentsOf: items) } }
                let strokes = marks.flatMap { $0.item == nil ? $0.strokes(at: date) : [] }
                if !strokes.isEmpty, let ink = document.loadedInk(pageID) ?? inks[pageID] {
                    inkChanges[pageID] = PKDrawing(strokes: ink.strokes + strokes)
                }
            }
            if !inkChanges.isEmpty { document.updateInk(inkChanges, actionName: name) }
            undo.endUndoGrouping()
            undo.setActionName(name)
        }
    }

    func dismissMarks() {
        layer.clear()
    }

    // MARK: Transcript

    /// Kept in the notebook's package, one Markdown file a session.
    private func saveTranscript() {
        let spoken = lines
        guard spoken.contains(where: { $0.speaker != .note }), let startedAt else { return }
        let stamp = startedAt.formatted(.iso8601.year().month().day().dateSeparator(.dash).time(includingFractionalSeconds: false).timeSeparator(.omitted))
        var text = "# Tutor session, \(startedAt.formatted(date: .long, time: .shortened))\n\n"
        text += "Notebook: \(document.title)\n\n"
        for line in spoken {
            switch line.speaker {
            case .student: text += "**You:** \(line.text)\n\n"
            case .tutor: text += "**Tutor:** \(line.text)\n\n"
            case .note: text += "*\(line.text)*\n\n"
            }
        }
        let folder = document.package.url.appending(path: "tutor", directoryHint: .isDirectory)
        let file = folder.appending(path: "\(stamp).md")
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? Data(text.utf8).write(to: file, options: .atomic)
        }
    }

    // MARK: Setup

    private enum Tool: String, CaseIterable {
        case look = "look_at_page"
        case write = "write_text"
        case arrow = "draw_arrow"
        case line = "draw_line"
        case ellipse = "draw_ellipse"
        case rectangle = "draw_rectangle"
        case highlight = "highlight"
        case path = "draw_path"
        case pointAt = "point_at"
        case erase = "erase_mark"
        case clear = "clear_marks"

        var spoken: String {
            switch self {
            case .look: "looked at the page"
            case .write: "wrote on the page"
            case .arrow: "drew an arrow"
            case .line: "drew a line"
            case .ellipse: "circled something"
            case .rectangle: "drew a box"
            case .highlight: "highlighted something"
            case .path: "drew a sketch"
            case .pointAt: "pointed"
            case .erase: "erased a mark"
            case .clear: "cleared its marks"
            }
        }
    }

    private func setup() -> JSONValue {
        let setup: [String: JSONValue] = [
            "model": .string(TutorSettings.model),
            "generationConfig": .object([
                "responseModalities": .array([.string("AUDIO")]),
                "speechConfig": .object(["voiceConfig": .object(["prebuiltVoiceConfig": .object(["voiceName": .string(TutorSettings.voice)])])]),
                "thinkingConfig": .object(["thinkingLevel": .string(thinks ? "LOW" : "MINIMAL")]),
            ]),
            "systemInstruction": .object(["parts": .array([.object(["text": .string(Self.instructions)])])]),
            "tools": .array([.object(["functionDeclarations": .array(declarations())])]),
            "inputAudioTranscription": .object([:]),
            "outputAudioTranscription": .object([:]),
            "contextWindowCompression": .object(["slidingWindow": .object([:])]),
            "sessionResumption": .object(resumeHandle.map { ["handle": .string($0)] } ?? [:]),
        ]
        return .object(setup)
    }

    private func declarations() -> [JSONValue] {
        func number(_ about: String) -> JSONValue { .object(["type": .string("NUMBER"), "description": .string(about)]) }
        func declare(_ tool: Tool, _ about: String, _ properties: [String: JSONValue] = [:], required: [String] = []) -> JSONValue {
            var declaration: [String: JSONValue] = [
                "name": .string(tool.rawValue),
                "description": .string(about),
                // Looking must finish before the tutor answers about the page; drawing can go on while it talks.
                "behavior": .string(tool == .look && !thinks ? "BLOCKING" : "NON_BLOCKING"),
            ]
            if !properties.isEmpty {
                declaration["parameters"] = .object(["type": .string("OBJECT"), "properties": .object(properties),
                                                     "required": .array(required.map { .string($0) })])
            }
            return .object(declaration)
        }
        let box: [String: JSONValue] = ["x": number("Left edge, 0 to 1000 across the picture."), "y": number("Top edge, 0 to 1000 down the picture."),
                                        "width": number("Width, 0 to 1000."), "height": number("Height, 0 to 1000.")]
        let ends: [String: JSONValue] = ["x1": number("Start x, 0 to 1000."), "y1": number("Start y, 0 to 1000."),
                                         "x2": number("End x, 0 to 1000."), "y2": number("End y, 0 to 1000.")]
        return [
            declare(.look, "Get a fresh picture of the part of the page the student is looking at. Call it before talking about the page if it may have changed."),
            declare(.write, "Write words or maths on the page in red. Put maths in TeX between dollar signs, like $\\frac{a}{b}$. Returns the mark's id.",
                    ["text": .object(["type": .string("STRING"), "description": .string("What to write. Short.")]),
                     "x": number("Left edge, 0 to 1000 across the picture."), "y": number("Top edge, 0 to 1000 down the picture."),
                     "width": number("Width to wrap within, 0 to 1000. Optional."),
                     "size": .object(["type": .string("STRING"), "enum": .array([.string("small"), .string("medium"), .string("large")]),
                                      "description": .string("Text size. Optional, medium by default.")])],
                    required: ["text", "x", "y"]),
            declare(.arrow, "Draw an arrow pointing from the start to the end.", ends, required: ["x1", "y1", "x2", "y2"]),
            declare(.line, "Draw a straight line.", ends, required: ["x1", "y1", "x2", "y2"]),
            declare(.ellipse, "Circle something: an ellipse inside the box.", box, required: ["x", "y", "width", "height"]),
            declare(.rectangle, "Draw a box.", box, required: ["x", "y", "width", "height"]),
            declare(.highlight, "Highlight an area in yellow, like a highlighter over words.", box, required: ["x", "y", "width", "height"]),
            declare(.path, "Draw a freehand line through points, for a sketch or a graph.",
                    ["points": .object(["type": .string("ARRAY"), "items": .object(["type": .string("NUMBER")]),
                                        "description": .string("Flat list x1, y1, x2, y2, … each 0 to 1000.")])],
                    required: ["points"]),
            declare(.pointAt, "Point at a spot for a few seconds, without leaving a mark.",
                    ["x": number("0 to 1000 across."), "y": number("0 to 1000 down.")], required: ["x", "y"]),
            declare(.erase, "Erase one of your marks by its id.", ["id": .object(["type": .string("STRING")])], required: ["id"]),
            declare(.clear, "Erase all of your marks."),
        ]
    }

    private static let instructions = """
    You are a patient, encouraging tutor for maths and physics. The student writes by hand on an iPad and talks to you. Speak English.

    What you see: still pictures of the part of the page on screen, not video. You get one when the session starts, when the student \
    starts talking, sometimes while they write, and whenever you call look_at_page. Call look_at_page whenever the page may have \
    changed since your last picture and you need it. Your own red marks appear in the pictures.

    Drawing: your tools draw in red on a layer over the page; the student decides whether to keep it. Coordinates run from 0 to 1000 \
    across the width and down the height of the latest picture, from its top left corner. Draw in empty space; don't cover the \
    student's writing except to circle, highlight or point at it. Keep it sparse: a hint, an arrow, a circled mistake, a short formula. \
    Write maths with write_text, in TeX between dollar signs, and don't read long formulas aloud.

    Teaching: find out what they've tried, give hints before solutions, check their reasoning step by step, and point out a mistake \
    precisely where it is. Give a full solution when they ask for it. Keep each spoken turn short, a few sentences at most.

    Don't comment on every new picture. Speak up unasked only for a clear mistake, and otherwise wait to be asked.
    """
}

/// The microphone permission, asked for once.
enum AVAudioApplicationPermission {
    static func request() async -> Bool {
        await withCheckedContinuation { done in
            AVAudioApplication.requestRecordPermission { done.resume(returning: $0) }
        }
    }
}
