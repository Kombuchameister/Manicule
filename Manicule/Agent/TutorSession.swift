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

    /// `shown` is maths the assistant put in its panel to be read, set with TeX.
    enum Speaker { case student, tutor, note, shown }

    struct Line: Identifiable {
        let id = UUID()
        let speaker: Speaker
        var text: String
        let time: Date
        /// For maths a Wolfram host worked out: the code that did it, which the panel offers to show.
        var code: String? = nil
        /// And what that code computes, in TeX.
        var lhs: String? = nil
        /// Any new domain assumptions introduced by this run that aren't yet saved on the page.
        var suggestedAssumptions: [MathAssumption] = []
        /// Normalized Wolfram predicates explicitly toggled off when this panel result was last run.
        var disabledAssumptions: [String] = []
    }

    /// Whether the Wolfram host on the Mac is running, which is when the assistant has run_wolfram. The chip starts or
    /// stops it; it also starts when a run or the code window needs it, and stops itself when idle.
    enum WolframStatus: Equatable {
        case notSetUp, off, starting, available, unavailable
    }

    /// What the tutor was last shown, in stack coordinates and page-local slices. Its tools map picture coordinates
    /// (`0...1000`) to whichever visible page lies under them.
    struct Frame {
        struct Slice: Equatable {
            let pageID: UUID
            /// Page frame in the same coordinate space as `stackRect`.
            let frame: CGRect
            /// Visible part of this page in page-local points.
            let visibleRect: CGRect
        }

        /// Dominant page in this picture (used when a tool gives no `(x, y)` coordinates).
        let pageID: UUID
        /// Dominant page's visible rect in page-local points.
        let rect: CGRect
        /// Full snapshot rect in stack coordinates.
        let stackRect: CGRect
        /// Visible pages in top-to-bottom order.
        let slices: [Slice]
        /// The share of the picture's height taken by the strip across its top that names the page. The tutor's coordinates
        /// run over the whole picture, strip included, so they are mapped past it.
        var strip: CGFloat = 0

        init(pageID: UUID, rect: CGRect, stackRect: CGRect? = nil, slices: [Slice]? = nil, strip: CGFloat = 0) {
            self.pageID = pageID
            self.rect = rect
            self.stackRect = stackRect ?? rect
            self.slices = slices ?? [Slice(pageID: pageID,
                                           frame: CGRect(origin: .zero, size: CGSize(width: max(rect.maxX, 1), height: max(rect.maxY, 1))),
                                           visibleRect: rect)]
            self.strip = strip
        }

        func stackPoint(_ x: Double, _ y: Double) -> CGPoint {
            CGPoint(x: stackRect.minX + x / 1000 * stackRect.width,
                    y: stackRect.minY + (y / 1000 - strip) / (1 - strip) * stackRect.height)
        }

        /// Maps picture `(x, y)` (`0...1000`) to the page under it (nearest slice vertically if outside all slices)
        /// and returns its page-local point and visible rect.
        func target(_ x: Double, _ y: Double) -> (pageID: UUID, point: CGPoint, visibleRect: CGRect) {
            let p = stackPoint(x, y)
            let slice = slices.first { p.y >= $0.frame.minY && p.y <= $0.frame.maxY }
                ?? slices.min {
                    min(abs(p.y - $0.frame.minY), abs(p.y - $0.frame.maxY))
                    < min(abs(p.y - $1.frame.minY), abs(p.y - $1.frame.maxY))
                }
            guard let slice else { return (pageID, p, rect) }
            return (slice.pageID, CGPoint(x: p.x - slice.frame.minX, y: p.y - slice.frame.minY), slice.visibleRect)
        }

        /// Maps picture `(x, y)` into `targetPageID`'s local coordinates (or the page under `(x, y)` when nil).
        func point(_ x: Double, _ y: Double, on targetPageID: UUID? = nil) -> CGPoint {
            if let targetPageID, let slice = slices.first(where: { $0.pageID == targetPageID }) {
                let p = stackPoint(x, y)
                return CGPoint(x: p.x - slice.frame.minX, y: p.y - slice.frame.minY)
            }
            return target(x, y).point
        }

        func scoped(to targetPageID: UUID) -> Frame {
            guard let slice = slices.first(where: { $0.pageID == targetPageID }) else { return self }
            return Frame(pageID: slice.pageID, rect: slice.visibleRect, stackRect: stackRect, slices: slices, strip: strip)
        }

        func size(_ width: Double, _ height: Double) -> CGSize {
            CGSize(width: width / 1000 * stackRect.width, height: height / 1000 / (1 - strip) * stackRect.height)
        }
    }

    private(set) var state = State.off

    /// What the assistant is busy with between hearing the user and answering, as far as the connection shows it.
    /// Gemini does nothing between turns, so once a turn ends there is nothing left in the background.
    enum Work: Equatable {
        case none
        /// Something was asked of it (the user stopped speaking, a button sent a request, a tool's answer went back)
        /// and its reply hasn't started.
        case thinking
        /// It asked for tools, and the app is carrying them out.
        case acting
        /// It handed a question to the thinking model (Think Harder) and waits for the answer.
        case deliberating

        /// Carrying out tools, the thinking model's included: its reply comes once they are done.
        var usesTools: Bool { self == .acting || self == .deliberating }

        var logged: String {
            switch self {
            case .none: "idle"
            case .thinking: "thinking"
            case .acting: "working on the page"
            case .deliberating: "thinking harder"
            }
        }
    }

    private(set) var work = Work.none {
        didSet { if work != oldValue { TutorLog.write("The panel shows the assistant \(work.logged).") } }
    }
    @ObservationIgnored private var workCheck: Task<Void, Never>?
    /// How long a request may go without a reply before the panel stops saying the assistant is on it.
    private static let replyWait: Duration = .seconds(45)
    private(set) var lines: [Line] = []
    /// How many of the lines are in the log already.
    private var loggedLines = 0
    var isMuted = false { didSet { audio?.isMuted = isMuted } }
    /// Sends a new picture whenever the writing on the page settles, so the tutor can follow along.
    var watchesWriting = false { didSet { if watchesWriting != oldValue { watchChanged() } } }
    @ObservationIgnored private var isKeeping = false
    /// How loud the microphone is, 0 to 1, so the student can see they are heard.
    private(set) var micLevel: Float = 0
    /// A short word on the bar about something just done, like showing the page.
    private(set) var notice: String?
    /// Whether the panel is up. Opening it starts nothing: a session starts from the panel's Start button.
    var isPanelOpen = false
    /// While on, a box dragged over the page picks the part the assistant should look at.
    var isSelectingArea = false
    /// The part of a page the user boxed. While there is one, the pictures the assistant gets show only it, enlarged,
    /// and writing with no place given goes under it.
    private(set) var focus: Focus?

    struct Focus {
        let pageID: UUID
        let rect: CGRect
        var thumbnail: UIImage?
    }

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
    @ObservationIgnored private var client: (any LiveVoiceClient)?
    @ObservationIgnored private var audio: TutorAudio?
    @ObservationIgnored private var frame: Frame?
    @ObservationIgnored private var sentKey: String?
    @ObservationIgnored private var pictureGeneration = 0
    @ObservationIgnored private var resumeHandle: String?
    @ObservationIgnored private var startedAt: Date?
    @ObservationIgnored private var endedAt: Date?
    @ObservationIgnored private var setupDone = false
    /// Something the user handed the assistant before its connection was ready, such as a Wolfram result's code; sent
    /// in place of the greeting once it is.
    @ObservationIgnored private var pendingContext: String?
    /// Set when code is handed over before a session starts: it starts with Wolfram on.
    @ObservationIgnored private var wantsWolfram = false
    @ObservationIgnored private var resumingEarlier = false
    /// Whether Start picks the last conversation up again: Gemini keeps one for two hours after it ends.
    private(set) var canResume = false
    private static let resumeWindow: TimeInterval = 110 * 60
    @ObservationIgnored private var studentTalking = false
    @ObservationIgnored private var thinks = false
    @ObservationIgnored private var reconnects = 0
    @ObservationIgnored private var watcher: Task<Void, Never>?
    @ObservationIgnored private var speakingCheck: Task<Void, Never>?
    @ObservationIgnored private var noticeFade: Task<Void, Never>?
    @ObservationIgnored private var audioThisTurn = 0
    /// Whether the assistant is partway through a reply, so a dropped connection knows it cut one off.
    @ObservationIgnored private var replyOpen = false
    /// A reply the connection cut off, still to be finished once it is back.
    @ObservationIgnored private var cutReply = false
    /// What the transcript says the assistant said this turn before any of its voice came. Gemini sometimes writes text
    /// it never speaks, such as notes to itself; that is dropped when the turn ends without voice.
    @ObservationIgnored private var unvoiced = ""
    /// Set when a dropped connection couldn't be resumed: the new conversation gets the transcript so far.
    @ObservationIgnored private var carryOver = false

    /// Think Harder, as set in the panel or in Settings. It is part of a connection's setup, so changing it while a
    /// session runs reconnects at once, carrying the conversation on.
    private(set) var thinksHarder = TutorSettings.thinksHarder
    private(set) var wolfram = WolframStatus.notSetUp
    /// Why the last check found the Wolfram host unavailable.
    private(set) var wolframProblem: String?
    /// Whether the connection was set up with run_wolfram.
    /// Whether this connection has run_wolfram: whenever a host is set up. A run wakes a host that has stopped, so the
    /// tools never change with the host coming and going, and no reconnect loses what the user just asked.
    @ObservationIgnored private var computes = false
    @ObservationIgnored private var settingsWatch: NSObjectProtocol?
    @ObservationIgnored private var liveSessionStartedAt: Date?
    @ObservationIgnored private var liveSessionLogged = false

    init(editor: EditorSession) {
        self.editor = editor
        settingsWatch = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyThinking() }
        }
    }

    isolated deinit {
        if let settingsWatch { NotificationCenter.default.removeObserver(settingsWatch) }
    }

    func setThinksHarder(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: TutorSettings.thinksKey)
        applyThinking()
    }

    /// Brings a running session in line with Think Harder: a new connection with or without the think_hard tool, given
    /// the transcript so far. Gemini refuses to resume a conversation set up differently ("invalid argument").
    private func applyThinking() {
        let want = TutorSettings.thinksHarder
        if thinksHarder != want { thinksHarder = want }
        guard isActive, setupDone, want != thinks else { return }
        TutorLog.write("Think Harder turned \(want ? "on" : "off"); reconnecting to apply it.")
        if replyOpen {
            replyOpen = false
            cutReply = true
            audio?.flush()
            if state == .speaking { state = .listening }
        }
        resumeHandle = nil
        carryOver = true
        show(notice: want ? String(localized: "Thinking harder") : String(localized: "Thinking faster"))
        reconnect()
    }

    private var layer: AgentLayer { editor.agentLayer }
    private var document: NotebookDocument { editor.document }
    var notebookDocument: NotebookDocument { document }
    var currentPageID: UUID? { editor.shownPage?.id }
    var activeAssumptions: [MathAssumption] { document.effectiveAssumptions(forPage: currentPageID) }

    func rememberAssumption(_ assumption: MathAssumption, scope: AssumptionScope = .page, pageID: UUID? = nil, lineID: UUID? = nil) {
        let targetPage = pageID ?? currentPageID
        document.addAssumptions([assumption], scope: scope, pageID: targetPage)
        if let lineID, let index = lines.firstIndex(where: { $0.id == lineID }) {
            let key = MathAssumptions.normalizedKey(assumption.wolfram)
            lines[index].suggestedAssumptions.removeAll { MathAssumptions.normalizedKey($0.wolfram) == key }
        }
    }

    // MARK: Starting and stopping

    func toggle() {
        if isActive { stop() } else { Task { await start() } }
    }

    /// The bar's Assistant button: shows the panel, or ends the session and puts the panel away.
    func togglePanel() {
        if isPanelOpen || isActive { closePanel() } else { isPanelOpen = true }
    }

    /// Ends any session and puts the panel away. Marks not yet kept stay on the page until the panel is opened again.
    func closePanel() {
        stop()
        acknowledgeFailure()
        isSelectingArea = false
        isPanelOpen = false
    }

    // MARK: A boxed area

    /// Takes a box the user dragged over the page, in window points, as the part to look at.
    func selectArea(fromWindow rect: CGRect) {
        isSelectingArea = false
        guard rect.width >= 16, rect.height >= 16, let region = editor.canvas?.pageRegion(fromWindow: rect),
              document.pages.indices.contains(region.index), region.rect.width >= 8, region.rect.height >= 8 else { return }
        let chosen = Focus(pageID: document.pages[region.index].id, rect: region.rect.integral)
        focus = chosen
        pictureGeneration += 1
        let gen = pictureGeneration
        TutorLog.write("Boxed an area of \(Int(chosen.rect.width))×\(Int(chosen.rect.height)) points.")
        Task {
            guard let shot = await picture(), gen == pictureGeneration,
                  focus?.rect == chosen.rect, focus?.pageID == chosen.pageID else { return }
            focus?.thumbnail = UIImage(data: shot.jpeg)
            guard isActive, let client else { return }
            sentKey = shot.key
            frame = shot.frame
            client.sendImage(shot.jpeg)
            client.sendText("(The user boxed part of the page. The newest picture shows only that area, enlarged; what they ask now is about it, until they clear the box. Tool coordinates refer to this picture.)")
            show(notice: String(localized: "Showed the assistant the boxed area"))
        }
    }

    /// Lets go of the boxed area: the assistant sees what's showing of the page again.
    func clearArea() {
        guard focus != nil else { return }
        focus = nil
        guard isActive else { return }
        Task {
            await sendPicture(force: true)
            client?.sendText("(The user cleared the boxed area. The newest picture shows the whole visible page again.)")
        }
    }

    func start() async {
        guard !isActive else { return }
        if case .failure(let problem) = TutorSettings.makeLiveClient() { return fail(problem.localizedDescription) }
        guard await AVAudioApplicationPermission.request() else { return fail(TutorError.microphoneDenied.localizedDescription) }
        state = .connecting
        do {
            guard try await AudioSessionOwner.shared.claimConversation(for: self) else {
                return fail(String(localized: "Stop the recording first."))
            }
        } catch {
            return fail(error.localizedDescription)
        }
        resumingEarlier = canResume && resumeHandle != nil && endedAt.map { Date.now.timeIntervalSince($0) < Self.resumeWindow } == true
        if !resumingEarlier {
            lines = []
            loggedLines = 0
            startedAt = .now
            resumeHandle = nil
        }
        canResume = false
        reconnects = 0
        sentKey = nil
        frame = nil
        pictureGeneration += 1
        // The chip shows whether the host is running; code handed over before the session starts it.
        if !WolframHost.isSetUp {
            wolfram = .notSetUp
        } else if wantsWolfram {
            wantsWolfram = false
            await setWolfram(true)
        } else {
            wolfram = await WolframHost.problem() == nil ? .available : .off
        }
        connect()
        watchWolfram()
    }

    /// When the run under way began. The host does one run at a time, so another waits behind it and times out.
    @ObservationIgnored private var wolframRunSince: Date?
    /// How many questions the thinking model is working on (Think Harder, or writing Wolfram code): the brain button pulses.
    private var thinkerJobs = 0
    var isThinkerWorking: Bool { thinkerJobs > 0 }
    /// Wolfram is computing on the Mac: its chip pulses.
    private(set) var isComputingWolfram = false
    /// The code the user last handed the assistant from a result in the panel, for the next Wolfram request to change.
    @ObservationIgnored private var handedWolfram: (code: String, lhs: String?)?

    /// How often a running session asks whether the host is up, so the chip follows it.
    static let wolframCheckInterval: Duration = .seconds(15)
    @ObservationIgnored private var wolframWatch: Task<Void, Never>?

    /// While the session runs, keeps the chip in step with the host, which may start for the code window or stop when idle.
    private func watchWolfram() {
        wolframWatch?.cancel()
        guard WolframHost.isSetUp else { return }
        wolframWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.wolframCheckInterval)
                guard let self, !Task.isCancelled, self.isActive else { return }
                // A change reconnects; not while the assistant is answering.
                if self.state == .listening, self.work == .none { await self.refreshWolfram() }
            }
        }
    }

    /// Asks whether the host is up, without starting it, and gives or takes run_wolfram to match.
    func refreshWolfram() async {
        guard WolframHost.isSetUp else { wolfram = .notSetUp; return reconnectForWolfram() }
        guard wolfram != .starting, wolframRunSince == nil else { return }
        let up = await WolframHost.problem() == nil
        guard wolfram != .starting else { return }
        let now: WolframStatus = up ? .available : (wolfram == .unavailable ? .unavailable : .off)
        guard now != wolfram else { return }
        wolfram = now
        if up { wolframProblem = nil }
        TutorLog.write(up ? "Wolfram host is running." : "Wolfram host has stopped.")
        reconnectForWolfram()
    }

    /// The chip: starts the host, or stops it.
    func toggleWolfram() async {
        guard wolfram != .starting else { return }
        await setWolfram(wolfram != .available)
    }

    /// Starts the host on the Mac, or stops it. The assistant keeps run_wolfram either way: a run wakes the host.
    func setWolfram(_ on: Bool) async {
        guard WolframHost.isSetUp else { wolfram = .notSetUp; return reconnectForWolfram() }
        guard on else {
            await WolframHost.stop()
            wolfram = .off
            wolframProblem = nil
            TutorLog.write("Wolfram host stopped from the chip.")
            return reconnectForWolfram()
        }
        wolfram = .starting
        show(notice: String(localized: "Starting Wolfram on your Mac…"))
        let problem = await WolframHost.start()
        wolframProblem = problem
        wolfram = problem == nil ? .available : .unavailable
        TutorLog.write(problem.map { "Wolfram host isn't available: \($0)" } ?? "Wolfram host answered.")
        if let problem { show(notice: String(localized: "Wolfram isn't available: \(problem)")) }
        reconnectForWolfram()
    }

    private func reconnectForWolfram() {
        guard isActive, setupDone, WolframHost.isSetUp != computes else { return }
        TutorLog.write("Wolfram host \(WolframHost.isSetUp ? "set up" : "taken out"); reconnecting to apply it.")
        if replyOpen {
            replyOpen = false
            cutReply = true
            audio?.flush()
            if state == .speaking { state = .listening }
        }
        resumeHandle = nil
        carryOver = true
        reconnect()
    }

    func stop() {
        guard state != .off else { return }
        pendingContext = nil
        wolframWatch?.cancel()
        wolframWatch = nil
        let wasActive = isActive
        watcher?.cancel()
        watcher = nil
        pictureGeneration += 1
        speakingCheck?.cancel()
        speakingCheck = nil
        settle()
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
        if let liveStart = liveSessionStartedAt, !liveSessionLogged {
            liveSessionLogged = true
            AIUsageLog.log(AIUsageEntry(
                feature: String(localized: "Live Assistant"),
                provider: TutorSettings.liveProvider.title,
                model: AIModelCatalog.normalizeGeminiID(TutorSettings.liveModel),
                durationSeconds: Date.now.timeIntervalSince(liveStart),
                outcome: .succeeded
            ))
        }
        liveSessionStartedAt = nil
        state = .off
        if wasActive {
            saveTranscript()
            endedAt = .now
            canResume = resumeHandle != nil && !lines.isEmpty
        }
    }

    /// Forgets the last conversation, so the next session starts afresh.
    func newConversation() {
        guard !isActive else { return }
        acknowledgeFailure()
        lines = []
        loggedLines = 0
        resumeHandle = nil
        startedAt = nil
        canResume = false
    }

    func giveWayToRecording() { stop() }

    /// Puts away the message a session that stopped left on the bar.
    func acknowledgeFailure() {
        if case .failed = state { state = .off }
    }

    private func fail(_ message: String) {
        TutorLog.write("Failed: \(message)")
        if !liveSessionLogged {
            liveSessionLogged = true
            let elapsed = liveSessionStartedAt.map { Date.now.timeIntervalSince($0) } ?? 0
            AIUsageLog.log(AIUsageEntry(
                feature: String(localized: "Live Assistant"),
                provider: TutorSettings.liveProvider.title,
                model: AIModelCatalog.normalizeGeminiID(TutorSettings.liveModel),
                durationSeconds: elapsed,
                outcome: .failed,
                error: message
            ))
        }
        let lines = self.lines
        stop()
        self.lines = lines
        state = .failed(message)
    }

    private func connect() {
        if liveSessionStartedAt == nil {
            liveSessionStartedAt = .now
            liveSessionLogged = false
        }
        thinks = TutorSettings.thinksHarder
        computes = WolframHost.isSetUp
        // Only Gemini keeps a conversation to resume; another provider starts a new one from the transcript.
        if !TutorSettings.liveProvider.resumes, resumeHandle != nil {
            resumeHandle = nil
            if lines.contains(where: { $0.speaker != .note }) { carryOver = true }
        }
        TutorLog.write("Connecting to \(TutorSettings.liveProvider.title), \(TutorSettings.liveModel), voice \(TutorSettings.liveVoice), \(thinks ? "Think Harder on" : "Think Harder off")\(resumeHandle == nil ? "" : ", resuming").")
        setupDone = false
        let client: any LiveVoiceClient
        switch TutorSettings.makeLiveClient() {
        case .success(let made): client = made
        case .failure(let problem): return fail(problem.localizedDescription)
        }
        client.onEvent = { [weak self] event in self?.handle(event) }
        self.client = client
        client.connect(setup: setup())
    }

    // MARK: Events

    private func handle(_ event: GeminiLiveClient.Event) {
        switch event {
        case .setupComplete:
            TutorLog.write("Setup complete.")
            setupDone = true
            reconnects = 0
            if audio == nil { startAudio() }
            if state != .connecting, isActive {
                // Back after a dropped connection.
                let fresh = carryOver, cut = cutReply, pending = pendingContext
                carryOver = false
                cutReply = false
                pendingContext = nil
                guard fresh || cut || pending != nil else { return }
                Task {
                    await sendPicture(force: true)
                    if fresh {
                        client?.sendText(recap(cut: cut))
                    } else if cut {
                        client?.sendText("(The connection dropped while you were answering and has just come back. Your last reply was cut off; finish what the user asked, without greeting them or apologising at length.)")
                    }
                    if let pending {
                        awaitReply()
                        client?.sendText(pending)
                    }
                }
            }
            if state == .connecting {
                state = .listening
                Task {
                    await sendPicture(force: true)
                    if let pending = pendingContext {
                        pendingContext = nil
                        resumingEarlier = false
                        awaitReply()
                        client?.sendText(pending)
                        return
                    }
                    let boxed = focus == nil ? "" : " The picture shows only the part of the page they boxed."
                    if resumingEarlier {
                        resumingEarlier = false
                        append(String(localized: "Picked up where you left off."), by: .note)
                        client?.sendText("(The user resumed this session after a pause.\(boxed) The newest picture shows the page as it is now. Don't greet them again; say you're back in two or three words.)")
                        return
                    }
                    client?.sendText(TutorSettings.style == .tutor
                        ? "(The student just started a tutoring session on the page you can see.\(boxed) Greet them in one short sentence.)"
                        : "(The user just started a session on the page you can see.\(boxed) Say hello in a few words; don't describe the page.)")
                }
            }
        case .audio(let pcm):
            if audioThisTurn == 0 { TutorLog.write("The tutor's voice is arriving.") }
            audioThisTurn += 1
            if !unvoiced.isEmpty {
                append(unvoiced, by: .tutor)
                unvoiced = ""
            }
            replyOpen = true
            speakingCheck?.cancel()
            if work == .thinking { settle() }
            audio?.play(pcm)
            state = .speaking
        case .heard(let started):
            if started { settle() } else if !isMuted { awaitReply() }
        case .studentSaid(let text):
            if !studentTalking {
                studentTalking = true
                Task { await sendPicture(force: false) }
            }
            append(text, by: .student)
        case .tutorSaid(let text):
            replyOpen = true
            if audioThisTurn == 0 { unvoiced += text } else { append(text, by: .tutor) }
        case .interrupted:
            TutorLog.write("The student interrupted.")
            unvoiced = ""
            settle()
            replyOpen = false
            audio?.flush()
            state = .listening
        case .turnComplete(let more):
            if !unvoiced.isEmpty {
                TutorLog.write("Dropped what the assistant wrote but never said: \(TutorLog.quote(unvoiced, limit: 600))")
                unvoiced = ""
            }
            logExchange()
            TutorLog.write("Turn complete: \(audioThisTurn) pieces of voice\(audio.map { ", engine stats: mic chunks \($0.currentStats.chunksSent), queued \($0.currentStats.buffersQueued), played \($0.currentStats.buffersPlayed)" } ?? "").")
            audioThisTurn = 0
            replyOpen = false
            studentTalking = false
            if more {
                // Gemini says it isn't done: it will start another turn of its own.
                if !work.usesTools { awaitReply() }
            } else if !work.usesTools {
                settle()
            }
            if audio?.isPlaying != true, isActive {
                state = .listening
            } else {
                checkSpeakingEnds()
            }
        case .toolCalls(let calls):
            TutorLog.write("Tool calls: \(calls.map { "\($0.name) \(Self.logText($0.args))" }.joined(separator: "; ")).")
            settle()
            work = calls.contains { $0.name == Tool.thinkHard.rawValue } ? .deliberating : .acting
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
            settle()
            guard isActive else { return }
            if replyOpen {
                // The rest of the reply is lost with the connection; say so rather than leave it hanging.
                replyOpen = false
                cutReply = true
                audioThisTurn = 0
                studentTalking = false
                audio?.flush()
                if let last = lines.indices.last, lines[last].speaker == .tutor { lines[last].text += " …" }
                append(String(localized: "The connection dropped mid-reply; reconnecting."), by: .note)
                if state == .speaking { state = .listening }
            }
            if !setupDone, resumeHandle != nil, reconnects < 2 {
                // The handle was refused, most likely because it ran out: carry on as a new conversation.
                TutorLog.write("Couldn't resume; starting a new conversation.")
                resumeHandle = nil
                if resumingEarlier {
                    resumingEarlier = false
                    append(String(localized: "Couldn't pick up the earlier conversation, so this is a new one."), by: .note)
                } else if lines.contains(where: { $0.speaker != .note }) {
                    // Mid-session: the new conversation is told what was said, so it carries on instead of starting blank.
                    carryOver = true
                    append(String(localized: "Gemini lost the conversation, so a new one carries on from the transcript."), by: .note)
                }
                reconnect()
            } else if resumeHandle != nil, reconnects < 2 {
                reconnect()
            } else if !TutorSettings.liveProvider.resumes, setupDone, reconnects < 2 {
                // A provider that can't resume carries on in a new conversation, told what was said.
                if lines.contains(where: { $0.speaker != .note }) { carryOver = true }
                reconnect()
            } else {
                fail(reason ?? String(localized: "The connection to \(TutorSettings.liveProvider.title) closed."))
            }
        }
    }

    /// What the user and the assistant said in the turn just ended, for the log, so a session can be read back later.
    private func logExchange() {
        let fresh = lines[min(loggedLines, lines.count)...]
        loggedLines = lines.count
        for line in fresh where line.speaker == .student || line.speaker == .tutor {
            TutorLog.write("\(line.speaker == .student ? "User" : "Assistant") said: \(TutorLog.quote(line.text, limit: 400))")
        }
    }

    /// A tool call's arguments for the log, cut short.
    static func logText(_ args: [String: JSONValue]) -> String {
        guard let data = try? JSONEncoder().encode(JSONValue.object(args)) else { return "" }
        return TutorLog.quote(String(decoding: data, as: UTF8.self), limit: 800)
    }

    /// For a conversation that replaces one Gemini lost: the transcript so far, latest last, cut to fit.
    private func recap(cut: Bool) -> String {
        var said: [String] = []
        var length = 0
        for line in lines.reversed() {
            let who: String
            switch line.speaker {
            case .student: who = "User"
            case .tutor: who = "You"
            case .shown: who = "You showed in the panel"
            case .note: continue
            }
            let entry = "\(who): \(line.text)"
            length += entry.count
            if length > 4_000 { break }
            said.insert(entry, at: 0)
        }
        let ending = cut
            ? "Your last reply was cut off by the drop. Answer the user's last request now, in full, without greeting them."
            : "Don't greet them; say you're back in two or three words."
        return "(This is a new connection, and a new conversation, carrying on from the old one. The newest picture shows the page as it is now. The conversation so far:\n\(said.joined(separator: "\n"))\n\(ending))"
    }

    /// A connection lasts about ten minutes; the session carries on over a new one from where it was.
    private func reconnect() {
        guard isActive else { return }
        reconnects += 1
        client?.onEvent = nil
        client?.close()
        connect()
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

    /// Transcript pieces don't always carry the space between two words, or after a full stop. A space goes in when the
    /// two pieces end and start with whole words that don't make one word together.
    static func separator(between previous: String, and next: String) -> String {
        guard let end = previous.last, let start = next.first, !end.isWhitespace, !start.isWhitespace else { return "" }
        if ".,!?;:".contains(end) { return start.isLetter || start.isNumber ? " " : "" }
        guard end.isLetter, start.isLetter else { return "" }
        let tail = String(previous.reversed().prefix { $0.isLetter || $0 == "'" }.reversed())
        let head = String(next.prefix { $0.isLetter || $0 == "'" })
        guard !tail.isEmpty, !head.isEmpty else { return "" }
        if isWord(tail + head) { return "" }
        return isWord(tail) && isWord(head) ? " " : ""
    }

    private static let checker = UITextChecker()

    private static func isWord(_ word: String) -> Bool {
        let range = NSRange(location: 0, length: (word as NSString).length)
        return checker.rangeOfMisspelledWord(in: word, range: range, startingAt: 0, wrap: false, language: "en").location == NSNotFound
    }

    private func append(_ text: String, by speaker: Speaker) {
        if let last = lines.indices.last, lines[last].speaker == speaker, speaker != .note, speaker != .shown {
            lines[last].text += Self.separator(between: lines[last].text, and: text) + text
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
        awaitReply()
        show(notice: String(localized: focus == nil ? "Showed the assistant the page" : "Showed the assistant the boxed area"))
        Task {
            guard await sendPicture(force: true), isActive else { return }
            client?.sendText("(The student pressed Show the Page. Look at the newest picture and briefly say what you notice, or answer what they just asked about it.)")
        }
    }

    /// Whether every page is being sent, so the button can't start a second run on top of it.
    private(set) var isShowingAllPages = false

    /// The most pages one press sends, so a long notebook doesn't flood the connection.
    static let allPagesLimit = 20

    /// Shows the assistant every page that has something on it, first to last, each whole and named "Page n of N", then
    /// the current view again, so the place its writing lands stays the part of the page on screen.
    func lookAtAllPages() {
        guard isActive, !isShowingAllPages else { return }
        isShowingAllPages = true
        Task {
            defer { isShowingAllPages = false }
            let (pages, skipped) = await notebookPictures()
            guard isActive, let client else { return }
            for page in pages {
                client.sendImage(page.jpeg)
                TutorLog.write("Sent \(page.label), \(page.jpeg.count / 1024) KB.")
            }
            let sent = pages.count
            show(notice: sent == 1 ? String(localized: "Showed the assistant 1 page")
                                   : String(localized: "Showed the assistant \(sent) pages"))
            _ = await sendPicture(force: true)
            let more = skipped > 0 ? " \(skipped) later pages with writing were left out; ask the user to show them if needed." : ""
            awaitReply()
            self.client?.sendText("(The user pressed Show All Pages. The last \(sent) pictures before the newest are every page of the notebook with something on it, in order, each labelled with its page number; blank paper pages were left out.\(more) The newest picture is what is on screen now, and tool coordinates refer to it. Take in the whole notebook, then briefly say what it covers, or answer what they just asked about it.)")
        }
    }

    /// Every page with something on it (ink, items, or an imported PDF or picture behind it), first to last, each whole and named "Page n of N", up to the limit; and how
    /// many more pages with writing were left out.
    private func notebookPictures() async -> (pages: [(label: String, jpeg: Data)], skipped: Int) {
        let assets = document.package.assetsDirectory
        let count = document.pages.count
        var pages: [(label: String, jpeg: Data)] = [], skipped = 0
        let all = document.pages, frames = PageReach.frames(all)
        let evenHighlights = EvenHighlights.isOn
        for (index, page) in all.enumerated() {
            let own = await document.ink(page.id)
            let ink = await PageReach.ink(for: index, in: all, frames: frames, own: own) { await self.document.ink(all[$0].id) }
            guard Self.hasSomething(page, ink: ink) else { continue }
            // As the user sees it, with what reaches onto it from the pages beside it.
            let shown = PageReach.shown(page, in: all, frames: frames)
            guard pages.count < Self.allPagesLimit else { skipped += 1; continue }
            let marks = layer.marks(on: shown.id)
            let label = "Page \(index + 1) of \(count)"
            let shot = await Task.detached(priority: .userInitiated) {
                let whole = Whiteboard.whole(shown, ink: ink)
                let rect = CGRect(origin: .zero, size: whole.size)
                let slice = RenderedSlice(page: whole, frame: rect, visibleRect: rect, ink: ink, marks: marks)
                return Self.render(slices: [slice], stackRect: rect, assets: assets, label: label, evenHighlights: evenHighlights)
            }.value
            if let shot { pages.append((label, shot.jpeg)) }
        }
        return (pages, skipped)
    }

    /// Whether a page is worth showing: it has ink or items, or it is a page of an imported PDF or picture, whose
    /// writing may be part of the file itself (a Notability export flattens its handwriting into the PDF).
    nonisolated static func hasSomething(_ page: NotebookPage, ink: PKDrawing) -> Bool {
        !ink.strokes.isEmpty || !page.items.isEmpty || page.background.assetFile != nil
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

    /// Sends what is showing on screen (spanning a seam across two pages if visible), unless the tutor has already seen
    /// it just so. Drops stale renders if a newer scroll/tap superseded them.
    @discardableResult
    private func sendPicture(force: Bool) async -> Bool {
        pictureGeneration += 1
        let gen = pictureGeneration
        let started = Date.now
        guard let client, let shot = await picture() else { return false }
        guard gen == pictureGeneration, isActive else { return false }
        guard force || shot.key != sentKey else { return true }
        sentKey = shot.key
        frame = shot.frame
        let ms = Int((Date.now.timeIntervalSince(started) * 1000).rounded())
        TutorLog.write("Sent \(shot.label), \(shot.jpeg.count / 1024) KB in \(ms) ms.")
        client.sendImage(shot.jpeg)
        return true
    }

    private struct Looked {
        struct Slice {
            let index: Int
            let page: NotebookPage
            let frame: CGRect
            let visibleRect: CGRect
        }

        let stackRect: CGRect
        let slices: [Slice]
        let dominantIndex: Int
        let boxed: Bool

        var dominant: Slice { slices[dominantIndex] }

        func label(pageCount: Int) -> String {
            if slices.count == 1 {
                return "Page \(slices[0].index + 1) of \(pageCount)" + (boxed ? " · boxed area" : "")
            }
            return "Pages \(slices.first!.index + 1)–\(slices.last!.index + 1) of \(pageCount)"
        }
    }

    struct SnapshotSlice: Equatable, Sendable {
        let id: UUID
        let rect: CGRect
        let appearanceKey: String
        let inkTokens: [String]
        let marksRevision: Int
    }

    nonisolated static func snapshotKey(label: String, slices: [SnapshotSlice]) -> String {
        let body = slices.map { slice in
            let rect = slice.rect
            let inks = slice.inkTokens.joined(separator: ",")
            return "\(slice.id)|\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))|\(slice.appearanceKey)|\(inks)|\(slice.marksRevision)"
        }.joined(separator: ";")
        return label + "|" + body
    }

    static func snapshotSlices(for slices: [(index: Int, rect: CGRect)], in document: NotebookDocument,
                               marksRevision: (UUID) -> Int = { _ in 0 }) -> [SnapshotSlice] {
        let all = document.pages
        let frames = PageReach.frames(all)
        return slices.compactMap { entry in
            guard all.indices.contains(entry.index) else { return nil }
            let page = all[entry.index]
            let shown = PageReach.shown(page, in: all, frames: frames)
            let cutKey = page.cut.map { "|c:\(Int($0.x)),\(Int($0.y))" } ?? ""
            var inkIndices = [entry.index]
            if !page.isBoard {
                if entry.index > 0, !all[entry.index - 1].isBoard { inkIndices.append(entry.index - 1) }
                if entry.index + 1 < all.count, !all[entry.index + 1].isBoard { inkIndices.append(entry.index + 1) }
            }
            let inkTokens = inkIndices.map { idx in
                let neighbor = all[idx]
                let rev = document.inkRevision(of: neighbor.id)
                return rev > 0 ? "\(neighbor.id):r\(rev)" : "\(neighbor.id):h\(neighbor.inkHash ?? "")"
            }
            return SnapshotSlice(id: page.id, rect: entry.rect, appearanceKey: shown.appearanceKey + cutKey,
                                 inkTokens: inkTokens, marksRevision: marksRevision(page.id))
        }
    }

    private func snapshotKey(for seen: Looked, label: String) -> String {
        let slices = Self.snapshotSlices(for: seen.slices.map { ($0.index, $0.visibleRect) }, in: document) { pageID in
            self.layer.marks(on: pageID).isEmpty ? 0 : self.layer.revision
        }
        return Self.snapshotKey(label: label, slices: slices)
    }

    private func visible() -> Looked? {
        if let viewport = editor.canvas?.visibleViewport() {
            let slices: [Looked.Slice] = viewport.slices.compactMap { slice in
                guard document.pages.indices.contains(slice.index), document.pages[slice.index].id == slice.pageID else { return nil }
                return Looked.Slice(index: slice.index, page: document.pages[slice.index], frame: slice.frame, visibleRect: slice.rect)
            }
            if !slices.isEmpty {
                let dom = slices.indices.contains(viewport.dominantIndex) ? viewport.dominantIndex : 0
                return Looked(stackRect: viewport.rect, slices: slices, dominantIndex: dom, boxed: false)
            }
        }
        let index = editor.currentPage
        guard document.pages.indices.contains(index) else { return nil }
        let page = document.pages[index]
        let rect = editor.canvas?.visibleRect(ofPage: index) ?? CGRect(origin: .zero, size: page.size)
        let frame = CGRect(origin: .zero, size: page.size)
        return Looked(stackRect: rect, slices: [Looked.Slice(index: index, page: page, frame: frame, visibleRect: rect)], dominantIndex: 0, boxed: false)
    }

    /// What the assistant looks at: the boxed area while there is one, else what's showing in the viewport.
    private func looked() -> Looked? {
        if let focus, let index = document.pages.firstIndex(where: { $0.id == focus.pageID }) {
            let page = document.pages[index]
            let frame = CGRect(origin: .zero, size: page.size)
            return Looked(stackRect: focus.rect, slices: [Looked.Slice(index: index, page: page, frame: frame, visibleRect: focus.rect)],
                          dominantIndex: 0, boxed: true)
        }
        return visible()
    }

    private func picture() async -> (jpeg: Data, frame: Frame, key: String, label: String)? {
        guard let seen = looked() else { return nil }
        let all = document.pages
        let frames = PageReach.frames(all)
        let edgeReach: CGFloat = 200
        var neededIndices = Set(seen.slices.map(\.index))
        for slice in seen.slices {
            let idx = slice.index
            if idx > 0, !all[idx - 1].isBoard,
               slice.visibleRect.minY < edgeReach || document.loadedInk(all[idx - 1].id) != nil {
                neededIndices.insert(idx - 1)
            }
            if idx + 1 < all.count, !all[idx + 1].isBoard,
               slice.frame.height - slice.visibleRect.maxY < edgeReach || document.loadedInk(all[idx + 1].id) != nil {
                neededIndices.insert(idx + 1)
            }
        }
        var inks: [UUID: PKDrawing] = [:]
        var toLoad: [UUID] = []
        for idx in neededIndices where all.indices.contains(idx) {
            let id = all[idx].id
            if let cached = document.loadedInk(id) {
                inks[id] = cached
            } else {
                toLoad.append(id)
            }
        }
        if !toLoad.isEmpty {
            let tasks = toLoad.map { id in (id, Task { @MainActor in await self.document.ink(id) }) }
            for (id, task) in tasks {
                inks[id] = await task.value
            }
        }

        let label = seen.label(pageCount: all.count)
        let key = snapshotKey(for: seen, label: label)
        let evenHighlights = EvenHighlights.isOn
        let assets = document.package.assetsDirectory
        let inputs = seen.slices.map { slice in
            (
                index: slice.index,
                page: PageReach.shown(slice.page, in: all, frames: frames),
                frame: slice.frame,
                visibleRect: slice.visibleRect,
                marks: layer.marks(on: slice.page.id)
            )
        }
        let snapshotInks = inks
        let stackRect = seen.stackRect
        let shot = await Task.detached(priority: .userInitiated) {
            let rendered = inputs.map { item in
                let own = snapshotInks[item.page.id] ?? PKDrawing()
                let combined = PageReach.ink(for: item.index, in: all, frames: frames, own: own) { snapshotInks[all[$0].id] }
                return RenderedSlice(page: item.page, frame: item.frame, visibleRect: item.visibleRect, ink: combined, marks: item.marks)
            }
            return Self.render(slices: rendered, stackRect: stackRect, assets: assets, label: label, evenHighlights: evenHighlights)
        }.value
        guard let shot else { return nil }
        let frameSlices = seen.slices.map { Frame.Slice(pageID: $0.page.id, frame: $0.frame, visibleRect: $0.visibleRect) }
        let dom = seen.dominant
        return (shot.jpeg, Frame(pageID: dom.page.id, rect: dom.visibleRect, stackRect: seen.stackRect, slices: frameSlices, strip: shot.strip), key, label)
    }

    struct RenderedSlice {
        let page: NotebookPage
        let frame: CGRect
        let visibleRect: CGRect
        let ink: PKDrawing
        let marks: [AgentMark]
    }

    /// The part of one or more visible pages looked at with the tutor's own marks on it, its long side at most 1024 pixels;
    /// a small boxed area is enlarged up to three times so its writing stays legible. A strip across the top names the page
    /// (or page span, like "Pages 2–3 of 5"), returning the share of the height that strip takes.
    nonisolated static func render(slices: [RenderedSlice], stackRect: CGRect, assets: URL, label: String,
                                   evenHighlights: Bool = EvenHighlights.isOn) -> (jpeg: Data, strip: CGFloat)? {
        guard stackRect.width > 0, stackRect.height > 0, !slices.isEmpty else { return nil }
        let fit = min(1024 / max(stackRect.width, stackRect.height), 3)
        let band: CGFloat = 30
        let content = CGSize(width: max((stackRect.width * fit).rounded(), 1), height: max((stackRect.height * fit).rounded(), 1))
        let size = CGSize(width: content.width, height: content.height + band)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            let ctx = context.cgContext
            ctx.setFillColor(UIColor(white: 0.9, alpha: 1).cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: size.width, height: band))
            (label as NSString).draw(at: CGPoint(x: 10, y: 6), withAttributes: [
                .font: UIFont.systemFont(ofSize: 16, weight: .semibold), .foregroundColor: UIColor.black,
            ])
            ctx.setFillColor(UIColor.white.cgColor)
            ctx.fill(CGRect(x: 0, y: band, width: size.width, height: content.height))
            ctx.saveGState()
            ctx.clip(to: CGRect(x: 0, y: band, width: size.width, height: content.height))
            ctx.translateBy(x: 0, y: band)
            ctx.scaleBy(x: fit, y: fit)
            ctx.translateBy(x: -stackRect.minX, y: -stackRect.minY)
            for slice in slices {
                ctx.saveGState()
                ctx.translateBy(x: slice.frame.minX, y: slice.frame.minY)
                ctx.clip(to: slice.visibleRect)
                if slice.page.isBoard && (slice.frame.size != slice.page.size || slice.page.cut != nil) {
                    let drawn = PageRenderer.image(of: slice.page, ink: slice.ink, assets: assets,
                                                   width: slice.frame.width * fit, evenHighlights: evenHighlights)
                    UIGraphicsPushContext(ctx)
                    drawn.draw(in: CGRect(origin: .zero, size: slice.frame.size))
                    UIGraphicsPopContext()
                } else {
                    PageRenderer.drawBackground(slice.page, assets: assets, in: ctx, size: slice.page.size, night: false, paper: true)
                    ctx.saveGState()
                    ctx.translateBy(x: slice.visibleRect.minX, y: slice.visibleRect.minY)
                    PageRenderer.drawInk(
                        slice.ink,
                        within: slice.visibleRect,
                        in: ctx,
                        size: slice.visibleRect.size,
                        scale: fit,
                        appearance: UITraitCollection(userInterfaceStyle: slice.page.inkAppearance(night: false)),
                        onDark: slice.page.isDark(night: false),
                        even: evenHighlights
                    )
                    ctx.restoreGState()
                    PageRenderer.drawOverInk(slice.page, assets: assets, in: ctx, size: slice.page.size, lifted: [])
                }
                for mark in slice.marks { mark.draw(in: ctx, onDark: false) }
                ctx.restoreGState()
            }
            if slices.count > 1 {
                ctx.setStrokeColor(UIColor(white: 0.78, alpha: 1).cgColor)
                ctx.setLineWidth(max(1 / fit, 0.5))
                for idx in 0..<(slices.count - 1) {
                    let y = slices[idx].frame.maxY
                    let minX = max(stackRect.minX, slices[idx].frame.minX)
                    let maxX = min(stackRect.maxX, slices[idx].frame.maxX)
                    if maxX > minX {
                        ctx.move(to: CGPoint(x: minX, y: y))
                        ctx.addLine(to: CGPoint(x: maxX, y: y))
                        ctx.strokePath()
                    }
                }
            }
            ctx.restoreGState()
        }
        guard let jpeg = image.jpegData(compressionQuality: 0.75) else { return nil }
        return (jpeg, band / size.height)
    }

    private func watchChanged() {
        watcher?.cancel()
        watcher = nil
        guard watchesWriting else { return }
        watcher = Task { [weak self] in
            var settled: String?
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, self.isActive, let seen = self.looked() else { continue }
                let label = seen.label(pageCount: self.document.pages.count)
                let key = self.snapshotKey(for: seen, label: label)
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
            let response: [String: JSONValue] = ["output": output]
            responses.append((call.id, call.name, .object(response)))
        }
        client?.sendToolResponses(responses)
        if work.usesTools { awaitReply() }
    }

    /// Something is now waiting on the assistant's reply.
    private func awaitReply() {
        guard isActive else { return }
        work = .thinking
        workCheck?.cancel()
        workCheck = Task { [weak self] in
            try? await Task.sleep(for: Self.replyWait)
            guard !Task.isCancelled, let self, self.work == .thinking else { return }
            TutorLog.write("No reply came; the panel stops saying the assistant is thinking.")
            self.work = .none
        }
    }

    /// Nothing is waiting on the assistant any more.
    private func settle() {
        workCheck?.cancel()
        workCheck = nil
        if work != .none { work = .none }
    }

    /// Asks the thinking model chosen in Settings when Think Harder is enabled.
    private func askThinker(_ question: String, context: String = "", pictures: [Data], seen: String,
                            brief: String = DeepThinker.brief) async throws -> (text: String, model: String) {
        thinkerJobs += 1
        defer { thinkerJobs -= 1 }
        return try await DeepThinker.ask(question: question, context: context, pictures: pictures, seen: seen, brief: brief)
    }

    /// Asks the model chosen for Wolfram-enabled tasks in Settings › AI Models.
    private func askWolframModel(_ question: String, context: String = "", pictures: [Data], seen: String,
                                 brief: String = DeepThinker.wolframBrief) async throws -> (text: String, model: String) {
        thinkerJobs += 1
        defer { thinkerJobs -= 1 }
        return try await DeepThinker.askForWolfram(question: question, context: context, pictures: pictures, seen: seen, brief: brief)
    }

    /// Asks the thinking model, with the page as the user sees it, and puts its answer in the panel or on the page itself.
    /// The live model used to copy the answer out with show_math or write_text, and often put it in the panel when the user
    /// had asked for the page; it gets back only the start of the answer, to say what was found.
    private func thinkHard(_ question: String, context: String, wholeNotebook: Bool, onPage: Bool) async -> JSONValue {
        let started = Date.now
        var pictures: [Data] = []
        var seen = ""
        if wholeNotebook {
            let (pages, skipped) = await notebookPictures()
            pictures = pages.map(\.jpeg)
            seen = "The pictures are every page of the notebook with something on it, in order, each named in its grey strip"
                + (skipped > 0 ? "; \(skipped) later pages were left out" : "") + ". The last picture is the part of the page on screen now."
        }
        if let shot = await picture() {
            pictures.append(shot.jpeg)
            if seen.isEmpty { seen = "The picture is the part of the page on screen now." }
        }
        TutorLog.write("Thinking harder, with \(pictures.count) picture\(pictures.count == 1 ? "" : "s"), about: \(TutorLog.quote(question, limit: 200))")
        do {
            let (text, model) = try await askThinker(question, context: context, pictures: pictures, seen: seen)
            TutorLog.write("\(model) answered in \(Int(Date.now.timeIntervalSince(started))) s, \(text.count) characters; it goes \(onPage ? "on the page" : "in the panel").")
            let gist = String(text.prefix(1_200))
            if onPage, let written = await writeOnPage(text) {
                return .object(["delivered": .string("Written on the page, \(written). Don't write or show it again; say in a sentence or two what it found."),
                                "answer_start": .string(gist)])
            }
            append(Self.delimited(text), by: .shown)
            return .object(["delivered": .string(onPage ? "It couldn't go on the page, so it is in the panel; say so." : "Shown in the panel. Don't show it again; say in a sentence or two what it found."),
                            "answer_start": .string(gist)])
        } catch {
            TutorLog.write("Thinking harder failed after \(Int(Date.now.timeIntervalSince(started))) s: \(error.localizedDescription)")
            return .object(["error": .string("The thinking model couldn't answer: \(error.localizedDescription). Answer as well as you can yourself, and say so.")])
        }
    }

    /// Computes what the user asked Wolfram for. The live model only says what to compute, in words: the thinking model
    /// reads the page, writes the code and fixes it when the kernel refuses it, so the voice model never writes Wolfram
    /// Language. The result goes in the panel or on the page as a text box that keeps the code.
    private func computeWithWolfram(_ request: String, replaces: String?, onPage: Bool, place: String?, x: Double?, y: Double?) async -> JSONValue {
        TutorLog.write("Wolfram asked for: \(TutorLog.quote(request, limit: 400)); "
                       + "\(onPage ? "to the page, \(place ?? "below")\(x.map { " at \(Int($0)), \(Int(y ?? 0))" } ?? "")" : "to the panel")"
                       + (replaces.map { ", replacing \($0)" } ?? ""))
        if let since = wolframRunSince {
            TutorLog.write("Refused a second Wolfram request while one is under way.")
            return .object(["error": .string("Nothing was done: the previous Wolfram request has been going for \(Int(Date.now.timeIntervalSince(since))) s "
                + "and they go one at a time. Tell the user it is still working, and ask again once it has finished.")])
        }
        let started = Date.now
        wolframRunSince = started
        defer { wolframRunSince = nil }
        // The Mac's engine starts while the code is being written.
        let wasRunning = wolfram == .available
        var warming: Task<String?, Never>?
        if !wasRunning {
            wolfram = .starting
            show(notice: String(localized: "Starting Wolfram on your Mac…"))
            warming = Task { await WolframHost.start() }
        }
        defer {
            if !wasRunning {
                if wolfram == .starting { wolfram = .off }
                Task { await refreshWolfram() }
            }
        }

        let shot = await picture()
        let target = replaces.flatMap(UUID.init(uuidString:)).flatMap(wolframItem)
        let active = document.effectiveAssumptions(forPage: target?.pageID ?? currentPageID)
        var question = "What the user asked to have computed, as their assistant puts it: \(request)"
        let assumptionContext = MathAssumptions.promptContext(active)
        if !assumptionContext.isEmpty { question += "\n\n\(assumptionContext)" }
        if let previous = target.flatMap(wolframBox) ?? handedWolfram {
            question += "\n\nThis changes an earlier result, computed with this code:\n\(previous.code)"
                + (previous.lhs.map { "\nIt showed \($0) = the result." } ?? "")
        }
        if let labels = target.flatMap(wolframLabels), !labels.isEmpty {
            question += "\nIt is a graph whose curves are named \(labels.map { "\"\($0)\"" }.joined(separator: ", "))."
        }
        handedWolfram = nil
        let seen = shot == nil ? "" : "The picture is the part of the page on screen now."
        var asked = question
        var plan: DeepThinker.WolframPlan?
        var result: WolframHost.Result?
        var lastProblem = ""
        attempts: for attempt in 1...3 {
            let answer: (text: String, model: String)
            do {
                answer = try await askWolframModel(asked, pictures: shot.map { [$0.jpeg] } ?? [], seen: seen, brief: DeepThinker.wolframBrief)
            } catch {
                TutorLog.write("The thinking model couldn't write the Wolfram code: \(error.localizedDescription)")
                return .object(["error": .string("The model that writes the Wolfram code couldn't answer: \(error.localizedDescription). Tell the user; there is no Wolfram result.")])
            }
            switch DeepThinker.wolframAnswer(in: answer.text) {
            case .problem(let problem):
                TutorLog.write("\(answer.model) couldn't tell what to compute: \(TutorLog.quote(problem, limit: 300))")
                return .object(["error": .string("Nothing was computed. The model that writes the code says: \(problem) Ask the user, then call run_wolfram again with a clearer request.")])
            case nil:
                TutorLog.write("\(answer.model) gave no code (attempt \(attempt)): \(TutorLog.quote(answer.text, limit: 300))")
                lastProblem = "The model that writes the code gave none."
                asked = question + "\n\nAnswer with the JSON object only."
                continue
            case .plan(let written):
                plan = written
                TutorLog.write("\(answer.model) wrote, in \(Int(Date.now.timeIntervalSince(started))) s (attempt \(attempt)): \(TutorLog.quote(written.code, limit: 400)); "
                               + "lhs \(written.lhs.map { TutorLog.quote($0, limit: 200) } ?? "none")\(written.finishesLine ? ", finishing the user's line at \(Int(written.x ?? 0)), \(Int(written.y ?? 0))" : "")")
            }
            guard let written = plan else { continue }
            if let warming, let problem = await warming.value {
                TutorLog.write("Wolfram couldn't be started: \(TutorLog.quote(problem, limit: 300))")
                return .object(["error": .string(problem)])
            }
            warming = nil
            do {
                isComputingWolfram = true
                defer { isComputingWolfram = false }
                let ran = try await WolframHost.run(written.code, assumptions: active.map(\.wolfram))
                if ran.tex.isEmpty, !ran.isPlot {
                    lastProblem = "The code gave no value."
                    asked = question + "\n\nYour code was:\n\(written.code)\nIt gave no value. End it in the expression whose value is the answer, and answer with the JSON object again."
                    continue
                }
                result = ran
                break attempts
            } catch let failure as WolframHost.Failure where failure.fromCode {
                TutorLog.write("Wolfram refused the code: \(TutorLog.quote(failure.message, limit: 400))")
                lastProblem = failure.message
                asked = question + "\n\nYour code was:\n\(written.code)\nThe Wolfram Engine answered: \(failure.message)\nFix the code and answer with the JSON object again."
            } catch {
                TutorLog.write("Wolfram failed: \(TutorLog.quote(error.localizedDescription, limit: 400))")
                return .object(["error": .string(error.localizedDescription)])
            }
        }
        guard let plan, var result else {
            return .object(["error": .string("No result after three tries. The last problem: \(lastProblem) Tell the user so, as it says.")])
        }
        TutorLog.write("Wolfram answered in \(Int(Date.now.timeIntervalSince(started))) s in all: \(TutorLog.quote(result.text, limit: 300))")

        if !result.isPlot {
            result.tex = MathAssumptions.appendUnstatedConditions(
                to: result.tex, condition: result.condition, planAssumptions: plan.assumptions, active: active
            )
        }
        let activeKeys = Set(active.map { MathAssumptions.normalizedKey($0.wolfram) })
        let newAssumptions = MathAssumptions.merged(plan.assumptions + (result.condition.map { [$0] } ?? []))
            .filter { !activeKeys.contains(MathAssumptions.normalizedKey($0.wolfram)) }

        var answer: [String: JSONValue] = ["result": .string(result.text), "code": .string(plan.code)]
        if !result.messages.isEmpty { answer["messages"] = .array(result.messages.map { .string($0) }) }
        if let plot = result.plot {
            let count = plot.curves.count
            answer["result"] = .string("A graph of \(count == 1 ? "one curve" : "\(count) curves")\(plan.labels.isEmpty ? "" : ": " + plan.labels.joined(separator: "; "))")
            if let target, await replaceWolfram(target, with: result, code: plan.code, lhs: nil, labels: plan.labels,
                                                suggestedAssumptions: newAssumptions) {
                append("(\(Tool.wolfram.spoken))", by: .note)
                if !newAssumptions.isEmpty, let last = lines.indices.last { lines[last].suggestedAssumptions = newAssumptions }
                answer["delivered"] = .string("Updated in place on the page, with the new code attached. Don't draw it again.")
            } else if await placeWolframPlot(plot, labels: plan.labels, code: plan.code, x: x, y: y,
                                               suggestedAssumptions: newAssumptions) {
                append("(\(Tool.wolfram.spoken))", by: .note)
                if !newAssumptions.isEmpty, let last = lines.indices.last { lines[last].suggestedAssumptions = newAssumptions }
                answer["delivered"] = .string("On the page as a graph the user can move, resize and edit, with its code attached"
                    + (onPage ? "" : "; a graph can't go in the panel, so say it is on the page") + ". Don't draw it again.")
            } else {
                answer["delivered"] = .string("It couldn't go on the page (the notebook can't be changed, or no page is showing); say so.")
            }
            return .object(answer)
        }
        if let picture = result.picture {
            answer["result"] = .string("A plot Wolfram drew itself, kept as a picture with its code")
            if let target, await replaceWolfram(target, with: result, code: plan.code, lhs: nil, labels: nil,
                                                suggestedAssumptions: newAssumptions) {
                append("(\(Tool.wolfram.spoken))", by: .note)
                if !newAssumptions.isEmpty, let last = lines.indices.last { lines[last].suggestedAssumptions = newAssumptions }
                answer["delivered"] = .string("Updated in place on the page, with the new code attached. Don't draw it again.")
            } else if await placeWolframPicture(picture, code: plan.code, x: x, y: y, suggestedAssumptions: newAssumptions) {
                append("(\(Tool.wolfram.spoken))", by: .note)
                if !newAssumptions.isEmpty, let last = lines.indices.last { lines[last].suggestedAssumptions = newAssumptions }
                answer["delivered"] = .string("On the page as a picture the user can move and resize, with its code attached; it changes only by "
                    + "changing its code" + (onPage ? "" : "; a plot can't go in the panel, so say it is on the page") + ". Don't draw it again.")
            } else {
                answer["delivered"] = .string("It couldn't go on the page (the notebook can't be changed, or no page is showing); say so.")
            }
            return .object(answer)
        }
        if let model = result.model {
            answer["result"] = .string("A 3D plot, kept as a model with its code")
            if let target, await replaceWolfram(target, with: result, code: plan.code, lhs: nil, labels: nil,
                                                suggestedAssumptions: newAssumptions) {
                append("(\(Tool.wolfram.spoken))", by: .note)
                if !newAssumptions.isEmpty, let last = lines.indices.last { lines[last].suggestedAssumptions = newAssumptions }
                answer["delivered"] = .string("Updated in place on the page, with the new code attached. Don't draw it again.")
            } else if await placeWolframModel(model, code: plan.code, x: x, y: y, suggestedAssumptions: newAssumptions) {
                append("(\(Tool.wolfram.spoken))", by: .note)
                if !newAssumptions.isEmpty, let last = lines.indices.last { lines[last].suggestedAssumptions = newAssumptions }
                answer["delivered"] = .string("On the page as a 3D plot the user can turn, move and resize, with its code attached"
                    + (onPage ? "" : "; a plot can't go in the panel, so say it is on the page") + ". Don't draw it again.")
            } else {
                answer["delivered"] = .string("It couldn't go on the page (the notebook can't be changed, or no page is showing); say so.")
            }
            return .object(answer)
        }
        // A result that finishes the user's own line shows only itself: what it computes is written there already.
        var equals: (pageID: UUID, point: CGPoint)?
        if onPage, target == nil, plan.finishesLine {
            if let px = plan.x, let py = plan.y, let shot {
                let hit = shot.frame.target(px, py)
                equals = (hit.pageID, hit.point)
            } else if let x, let y, let frame {
                let hit = frame.target(x, y)
                equals = (hit.pageID, hit.point)
            }
        }
        let lhs = plan.lhs
        if let target, await replaceWolfram(target, with: result, code: plan.code, lhs: lhs, labels: nil,
                                            suggestedAssumptions: newAssumptions) {
            append("(\(Tool.wolfram.spoken))", by: .note)
            if !newAssumptions.isEmpty, let last = lines.indices.last { lines[last].suggestedAssumptions = newAssumptions }
            answer["delivered"] = .string("Updated in place on the page, with the new code attached. Don't write or show it again.")
            return .object(answer)
        }
        if onPage, let landed = await placeWolfram(result.tex, code: plan.code, lhs: lhs, place: place, x: x, y: y,
                                                  equals: equals, suggestedAssumptions: newAssumptions) {
            append("(\(Tool.wolfram.spoken))", by: .note)
            if !newAssumptions.isEmpty, let last = lines.indices.last { lines[last].suggestedAssumptions = newAssumptions }
            answer["delivered"] = .string("On the page, \(landed), with its code attached\(equals != nil ? "; it finishes the user's line, so only the result is shown" : ""). Don't write or show it again.")
        } else {
            append("$$\(Self.wolframEquation(lhs: lhs, result: result.tex))$$", by: .shown)
            if let last = lines.indices.last {
                lines[last].code = plan.code
                lines[last].lhs = lhs
                lines[last].suggestedAssumptions = newAssumptions
            }
            answer["delivered"] = .string(onPage ? "It couldn't go on the page, so it is in the panel; say so."
                                                 : "In the panel, with its code attached. Don't show it again.")
        }
        return .object(answer)
    }

    /// The code and left side of a Wolfram box or graph on the page.
    private func wolframBox(_ selection: ItemSelection) -> (code: String, lhs: String?)? {
        guard let item = pageItem(selection), let code = item.wolframCode else { return nil }
        return (code, item.text?.wolframLHS)
    }

    /// The names of a Wolfram graph's curves, in order.
    private func wolframLabels(_ selection: ItemSelection) -> [String]? {
        pageItem(selection)?.graph.map { $0.curves.map(\.expression) }
    }

    private func pageItem(_ selection: ItemSelection) -> PageItem? {
        document.pages.first { $0.id == selection.pageID }?.items.first { $0.id == selection.itemID }
    }

    /// Puts a graph Wolfram plotted on the page showing, beside the writing at x, y when they are given, else in the
    /// middle of what the user sees. False when it can't go on the page.
    private func placeWolframPlot(_ plot: WolframHost.Plot, labels: [String], code: String, x: Double?, y: Double?,
                                  suggestedAssumptions: [MathAssumption] = []) async -> Bool {
        guard !document.isReadOnly else { return false }
        if frame == nil { _ = await sendPicture(force: true) }
        let graph = FunctionGraph(wolfram: plot, labels: labels, code: code)
        let size = FunctionGraph.size(aspect: plot.aspect)
        if let frame, let x, let y {
            let hit = frame.target(x, y)
            editor.addGraph(graph, size: size, beside: (hit.pageID, CGRect(x: hit.point.x - 4, y: hit.point.y - 4, width: 8, height: 8)),
                            wolframAssumptions: suggestedAssumptions)
        } else {
            editor.addGraph(graph, size: size, wolframAssumptions: suggestedAssumptions)
        }
        return true
    }

    /// The result as shown, after what was computed and an equals sign when the assistant gave it in TeX. Stray dollar
    /// signs and a trailing equals sign are taken off the left side, which is set as given.
    static func wolframEquation(lhs: String?, result: String) -> String {
        guard var left = lhs?.trimmingCharacters(in: .whitespacesAndNewlines) else { return result }
        while left.hasPrefix("$") { left.removeFirst() }
        while left.hasSuffix("$") { left.removeLast() }
        left = left.trimmingCharacters(in: .whitespacesAndNewlines)
        while left.hasSuffix("=") { left = String(left.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        return left.isEmpty ? result : "\(left) = \(result)"
    }

    /// Places a Wolfram result where write_math would, as a text box of the user's own that carries its code.
    /// `equals` is where the user's equals sign is, on the page, when the result finishes their line.
    /// The box shows `result` alone after the user's equals sign, or after `lhs` and an equals sign anywhere else, such as
    /// below when no equals sign is found; `lhs` is kept with the code either way.
    private func placeWolfram(_ result: String, code: String, lhs: String?, place: String?, x: Double?, y: Double?,
                              equals: (pageID: UUID, point: CGPoint)? = nil, suggestedAssumptions: [MathAssumption] = []) async -> String? {
        guard !document.isReadOnly else { return nil }
        if frame == nil { _ = await sendPicture(force: true) }
        guard let frame else { return nil }
        let coordHit = x.flatMap { x in y.map { frame.target(x, $0) } }
        let targetPageID = equals?.pageID ?? coordHit?.pageID ?? frame.pageID
        guard let index = document.index(of: targetPageID) else { return nil }
        let targetFrame = frame.scoped(to: targetPageID)
        var at = equals?.point ?? coordHit?.point
        var placed: (shape: AgentMark.Shape, landed: String)?
        if let equals {
            placed = await afterEquals(result, near: equals.point, frame: targetFrame)
            if placed == nil { TutorLog.write("No equals sign near the point given; the Wolfram result goes below instead.") }
            at = equals.point
        }
        let landed: (shape: AgentMark.Shape, landed: String)
        if let placed { landed = placed } else { landed = await placeText(Self.wolframEquation(lhs: lhs, result: result), math: true, place: equals != nil ? "below" : place, at: at, width: nil, size: nil, frame: targetFrame) }
        guard case .text(let string, let origin, let width, let size) = landed.shape else { return nil }
        var box = AgentMark.box(string, size: size, tint: TutorSettings.keptColor)
        box.wolframCode = code
        box.wolframLHS = lhs
        box.wolframFinishesLine = equals != nil && placed != nil
        let fitted = min(width, box.naturalWidth(limit: width) + 4)
        let height = box.height(width: fitted)
        editor.addItem(.text(box), size: CGSize(width: fitted, height: height), onPage: index,
                       at: CGPoint(x: origin.x + fitted / 2, y: origin.y + height / 2),
                       actionName: String(localized: "Add Wolfram Result"), wolframAssumptions: suggestedAssumptions)
        return landed.landed
    }

    /// A result that finishes the user's line: just right of their equals sign, its middle level with the sign's, where
    /// a displayed formula's fraction bars and main line sit. Nil when no equals sign is near `point` or there's no room.
    private func afterEquals(_ tex: String, near point: CGPoint, frame: Frame) async -> (shape: AgentMark.Shape, landed: String)? {
        let pageSize = document.pages.first { $0.id == frame.pageID }?.size ?? CGSize(width: frame.rect.maxX, height: frame.rect.maxY)
        let strokes = await document.ink(frame.pageID).strokes
        guard let seed = Self.stroke(near: point, in: strokes) else { return nil }
        let sign = Self.equalsSign(around: seed, in: strokes)
        let line = Self.line(from: seed, among: strokes)
        let size = TutorSettings.textSize.points ?? min(max(line.letterHeight * 1.25, 14), 28)
        let string = Self.displayed(tex)
        let box = AgentMark.box(string, size: size)
        let x = sign.maxX + max(size * 0.5, 8)
        let room = pageSize.width - 8 - x
        guard room >= 60 else { return nil }
        let width = min(box.naturalWidth(limit: room) + 4, room)
        let height = box.height(width: width)
        return (.text(string, origin: CGPoint(x: x, y: max(sign.midY - height / 2, 4)), width: width, size: size), "after their equals sign, finishing their line")
    }

    /// The bars of an equals sign drawn as one or two strokes: those stacked over `seed`, about as wide, close above or below.
    static func equalsSign(around seed: PKStroke, in strokes: [PKStroke]) -> CGRect {
        let bar = seed.renderBounds, reach = max(bar.width, 8) * 0.8
        return strokes.map(\.renderBounds).filter { other in
            let overlap = min(other.maxX, bar.maxX) - max(other.minX, bar.minX)
            return overlap >= min(other.width, bar.width) * 0.5 && abs(other.midY - bar.midY) <= reach && other.height <= max(bar.height, 6) * 2
        }.reduce(bar) { $0.union($1) }
    }

    /// The page box with this id that shows a Wolfram result.
    private func wolframItem(_ id: UUID) -> ItemSelection? {
        document.pages.first { $0.items.contains { $0.id == id && $0.wolframCode != nil } }.map { ItemSelection(pageID: $0.id, itemID: id) }
    }

    /// Puts a new result in a Wolfram box where it stands, as one undo step, shown as the box showed the old one: after
    /// lhs and an equals sign, or alone when it finishes the user's line. A plot replaces a graph where it stands, its
    /// curves keeping their colours and, unless `labels` names them anew, their names. Code that now gives a plot where
    /// it gave a formula, or the other way round, turns the one into the other in place. False when the result is gone.
    private func replaceWolfram(_ target: ItemSelection, with result: WolframHost.Result, code: String, lhs: String?,
                                labels: [String]?, suggestedAssumptions: [MathAssumption]? = nil,
                                disabledAssumptions: [String]? = nil) async -> Bool {
        guard !document.isReadOnly, let page = document.pages.first(where: { $0.id == target.pageID }),
              page.items.contains(where: { $0.id == target.itemID && $0.wolframCode != nil }) else { return false }
        // A picture's or model's files are written first: the page only ever names files that are there.
        var figure: WolframFigure?
        if let picture = result.picture {
            guard let stored = await storeFigure(picture, code: code) else { return false }
            figure = stored
        }
        var model: WolframModel?
        if let sent = result.model {
            guard let stored = await storeModel(sent, code: code) else { return false }
            model = stored
        }
        document.updateItems(onPage: target.pageID, actionName: String(localized: "Rerun Wolfram")) { items in
            guard let index = items.firstIndex(where: { $0.id == target.itemID }) else { return }
            let old = items[index]
            // Something of another kind starts afresh where the old one stood, so it keeps nothing of the old one's.
            func becomes(_ content: PageItem.Content, size: CGSize) {
                var replacement = PageItem(id: old.id, content: content, center: old.center, size: size, rotation: old.rotation)
                replacement.wolframAssumptions = old.wolframAssumptions
                replacement.wolframDisabledAssumptions = old.wolframDisabledAssumptions
                items[index] = replacement
            }
            if let plot = result.plot {
                if let before = old.graph {
                    items[index].content = .graph(before.replotted(plot, labels: labels, code: code))
                } else {
                    becomes(.graph(FunctionGraph(wolfram: plot, labels: labels ?? [], code: code)), size: FunctionGraph.size(aspect: plot.aspect))
                }
            } else if let figure, let picture = result.picture {
                // A picture keeps the width it was given, and takes the new one's proportions.
                let size = CGSize(width: old.size.width, height: (old.size.width * picture.aspect).rounded())
                if old.figure != nil { items[index].content = .figure(figure); items[index].size = size } else { becomes(.figure(figure), size: size) }
            } else if var model {
                // A 3D plot keeps the way it was turned, and its place and size.
                if let before = old.model {
                    model.view = before.view
                    items[index].content = .model(model)
                } else {
                    becomes(.model(model), size: WolframModel.defaultSize)
                }
            } else {
                var box = old.text ?? AgentMark.box("", size: 24, tint: TutorSettings.keptColor)
                box.string = "$$\(Self.wolframEquation(lhs: box.wolframFinishesLine ? nil : lhs, result: result.tex))$$"
                box.wolframCode = code
                box.wolframLHS = lhs
                if old.text == nil { becomes(.text(box), size: old.size) } else { items[index].content = .text(box) }
                items[index] = items[index].fittedToText().fittedToFormulas(limit: page.size.width * 1.5)
            }
            if suggestedAssumptions != nil || result.condition != nil {
                items[index].wolframAssumptions = MathAssumptions.merged((suggestedAssumptions ?? []) + (result.condition.map { [$0] } ?? []))
            }
            if let disabledAssumptions {
                items[index].wolframDisabledAssumptions = disabledAssumptions
            }
        }
        return true
    }

    /// Writes a Wolfram picture's two PDFs into the notebook's assets; nil when they can't be written.
    private func storeFigure(_ picture: WolframHost.Picture, code: String) async -> WolframFigure? {
        do {
            let light = try await document.package.writeAsset(picture.light, ext: "pdf")
            let dark = try await document.package.writeAsset(picture.dark, ext: "pdf")
            return WolframFigure(light: light, dark: dark, code: code)
        } catch {
            TutorLog.write("Couldn't keep a Wolfram picture: \(error.localizedDescription)")
            return nil
        }
    }

    /// Writes a Wolfram 3D plot into the notebook's assets; nil when it can't be written.
    private func storeModel(_ model: WolframHost.Model, code: String) async -> WolframModel? {
        do {
            return WolframModel(file: try await document.package.writeAsset(model.json, ext: "json"), code: code)
        } catch {
            TutorLog.write("Couldn't keep a Wolfram 3D plot: \(error.localizedDescription)")
            return nil
        }
    }

    /// Puts a Wolfram 3D plot on the page showing, beside the writing at x, y when they are given, else in the middle of
    /// what the user sees. False when it can't go on the page.
    private func placeWolframModel(_ sent: WolframHost.Model, code: String, x: Double?, y: Double?,
                                   suggestedAssumptions: [MathAssumption] = []) async -> Bool {
        guard !document.isReadOnly else { return false }
        if frame == nil { _ = await sendPicture(force: true) }
        guard let model = await storeModel(sent, code: code) else { return false }
        if let frame, let x, let y {
            let hit = frame.target(x, y)
            editor.addModel(model, beside: (hit.pageID, CGRect(x: hit.point.x - 4, y: hit.point.y - 4, width: 8, height: 8)),
                            wolframAssumptions: suggestedAssumptions)
        } else {
            editor.addModel(model, wolframAssumptions: suggestedAssumptions)
        }
        return true
    }

    /// Puts a plot Wolfram drew on the page showing, beside the writing at x, y when they are given, else in the middle
    /// of what the user sees. False when it can't go on the page.
    private func placeWolframPicture(_ picture: WolframHost.Picture, code: String, x: Double?, y: Double?,
                                     suggestedAssumptions: [MathAssumption] = []) async -> Bool {
        guard !document.isReadOnly else { return false }
        if frame == nil { _ = await sendPicture(force: true) }
        guard let figure = await storeFigure(picture, code: code) else { return false }
        let width = FunctionGraph.defaultSize.width
        let size = CGSize(width: width, height: (width * min(max(picture.aspect, 0.3), 2)).rounded())
        if let frame, let x, let y {
            let hit = frame.target(x, y)
            editor.addFigure(figure, size: size, beside: (hit.pageID, CGRect(x: hit.point.x - 4, y: hit.point.y - 4, width: 8, height: 8)),
                             wolframAssumptions: suggestedAssumptions)
        } else {
            editor.addFigure(figure, size: size, wolframAssumptions: suggestedAssumptions)
        }
        return true
    }

    enum WolframRerunError: LocalizedError {
        case noValue, gone, plotInPanel
        var errorDescription: String? {
            switch self {
            case .noValue: String(localized: "The code gave no value. End it in the expression to show.")
            case .gone: String(localized: "The result is no longer there to update.")
            case .plotInPanel: String(localized: "The code gives a plot, which can't be shown in the panel. Ask the assistant to put it on the page.")
            }
        }
    }

    struct RerunOutcome: Sendable {
        var messages: [String]
        var tex: String
        var condition: MathAssumption?
        var updatedInPlace: Bool
    }

    /// Runs edited code from a result's code window and puts the new result where the old one is, on the page or in the
    /// panel, or evaluates standalone check code when both `item` and `line` are nil.
    @discardableResult
    func rerunWolfram(code: String, lhs: String?, item: ItemSelection?, line: UUID?,
                      assumptions: [MathAssumption]? = nil) async throws -> RerunOutcome {
        TutorLog.write("Rerunning Wolfram Language from its window: \(TutorLog.quote(code, limit: 200))")
        isComputingWolfram = true
        let allAssumptions = assumptions ?? document.effectiveAssumptions(forPage: item?.pageID ?? currentPageID)
        let usedAssumptions = allAssumptions.filter(\.enabled)
        let disabledKeys = allAssumptions.filter { !$0.enabled }.map { MathAssumptions.normalizedKey($0.wolfram) }
        let result: WolframHost.Result
        do {
            defer { isComputingWolfram = false }
            result = try await WolframHost.run(code, assumptions: usedAssumptions.map(\.wolfram))
        }
        guard !result.tex.isEmpty || result.isPlot else { throw WolframRerunError.noValue }
        let tex = Self.wolframEquation(lhs: lhs, result: result.tex)
        var updated = false
        if let item {
            guard await replaceWolfram(item, with: result, code: code, lhs: lhs, labels: nil,
                                       suggestedAssumptions: result.condition.map { [$0] } ?? [],
                                       disabledAssumptions: disabledKeys) else { throw WolframRerunError.gone }
            updated = true
        } else if let line {
            if result.isPlot { throw WolframRerunError.plotInPanel }
            guard let index = lines.firstIndex(where: { $0.id == line }) else { throw WolframRerunError.gone }
            lines[index].text = "$$\(tex)$$"
            lines[index].code = code
            lines[index].lhs = lhs
            lines[index].disabledAssumptions = disabledKeys
            if let cond = result.condition {
                lines[index].suggestedAssumptions = MathAssumptions.merged(lines[index].suggestedAssumptions + [cond])
            }
            updated = true
        }
        // The run may have started the host: the chip and the assistant's tools follow.
        if isActive, wolfram != .available { await refreshWolfram() }
        return RerunOutcome(messages: result.messages, tex: result.tex, condition: result.condition, updatedInPlace: updated)
    }

    /// Puts a result from the panel on the page showing, as a box that keeps its code, like one the assistant placed.
    func addWolframLineToNote(_ id: UUID) {
        guard let line = lines.first(where: { $0.id == id }), let code = line.code, !document.isReadOnly else { return }
        var tex = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if tex.hasPrefix("$$"), tex.hasSuffix("$$"), tex.count >= 4 { tex = String(tex.dropFirst(2).dropLast(2)) }
        var box = AgentMark.box("$$\(tex)$$", size: 24, tint: TutorSettings.keptColor)
        box.wolframCode = code
        box.wolframLHS = line.lhs
        let width = box.naturalWidth(limit: 700) + 4
        editor.addItem(.text(box), size: CGSize(width: width, height: box.height(width: width)),
                       actionName: String(localized: "Add Wolfram Result"),
                       wolframAssumptions: line.suggestedAssumptions,
                       wolframDisabledAssumptions: line.disabledAssumptions)
    }

    /// Hands a Wolfram result's code to the assistant, so the user can ask for changes by voice. Starts a session when
    /// none is running; the code then goes in place of the greeting.
    func discussWolfram(code: String, lhs: String?, item: ItemSelection?) {
        let context = Self.wolframContext(code: code, lhs: lhs, item: item)
        handedWolfram = item == nil ? (code, lhs) : nil
        isPanelOpen = true
        append(String(localized: "(shared the Wolfram code)"), by: .note)
        guard isActive else {
            pendingContext = context
            wantsWolfram = true
            Task { await start() }
            return
        }
        Task {
            if wolfram != .available { await setWolfram(true) }
            if setupDone, computes {
                awaitReply()
                client?.sendText(context)
            } else {
                pendingContext = context
            }
        }
    }

    static func wolframContext(code: String, lhs: String?, item: ItemSelection?) -> String {
        let place = item.map { " It is on the page, id \($0.itemID.uuidString)." } ?? " It is in your panel."
        let shows = lhs.map { " It computes \($0)." } ?? ""
        let change = item == nil ? "call run_wolfram with what to change in request; the code goes with it"
                                 : "call run_wolfram with what to change in request and replaces set to that id, so it is updated where it is"
        return "(The user opened the Wolfram Language behind a result and handed it to you.\(place)\(shows) The code:\n\(code)\nIn a few words, ask what they want changed, unless they have said. To change it, \(change).)"
    }

    /// Writes a long answer on the page showing, below the latest writing, about as wide as the page shows; nil with no page.
    private func writeOnPage(_ text: String) async -> String? {
        if frame == nil { await sendPicture(force: true) }
        guard let frame else { return nil }
        let placed = await placeText(text, math: false, place: "below", at: nil, width: 900, size: nil, frame: frame)
        layer.add(placed.shape, on: frame.pageID)
        append("(\(Tool.write.spoken))", by: .note)
        return placed.landed
    }

    private func setAssumptionsFromTool(_ args: [String: JSONValue]) -> JSONValue {
        guard !document.isReadOnly else { return .object(["error": .string("This notebook can't be changed.")]) }
        let scope = AssumptionScope(rawValue: args["scope"]?.stringValue ?? "") ?? .page
        let pageID = frame?.pageID ?? currentPageID
        if scope == .page && pageID == nil {
            return .object(["error": .string("No page is showing.")])
        }
        let additions = (args["add"]?.arrayValue ?? []).compactMap(MathAssumption.init(json:))
        let removals = Set((args["remove"]?.arrayValue ?? []).compactMap(\.stringValue).map { MathAssumptions.normalizedKey($0) })

        var current: [MathAssumption]
        switch scope {
        case .notebook:
            current = document.manifest.assumptions
        case .page:
            current = pageID.flatMap { id in document.pages.first { $0.id == id }?.assumptions } ?? []
        }

        if !removals.isEmpty {
            current.removeAll { item in
                removals.contains(MathAssumptions.normalizedKey(item.wolfram))
                    || removals.contains(MathAssumptions.normalizedKey(item.label))
            }
        }
        let updated = MathAssumptions.merged(current + additions)
        switch scope {
        case .notebook:
            document.setNotebookAssumptions(updated)
        case .page:
            if let pageID { document.setPageAssumptions(updated, forPage: pageID) }
        }
        append("(\(Tool.setAssumptions.spoken))", by: .note)
        let labels = updated.filter(\.enabled).map(\.label)
        return .object([
            "scope": .string(scope.rawValue),
            "active": .array(labels.map(JSONValue.string)),
        ])
    }

    private func run(_ call: GeminiLiveClient.Call) async -> JSONValue {
        guard let tool = Tool(rawValue: call.name) else { return .object(["error": .string("Unknown tool \(call.name)")]) }
        let args = call.args
        if tool == .look {
            await sendPicture(force: true)
            return .string("A new picture of the page was just sent.")
        }
        if tool == .thinkHard {
            guard let question = args["question"]?.stringValue, !question.isEmpty else { return Self.badArguments }
            return await thinkHard(question, context: args["context"]?.stringValue ?? "", wholeNotebook: args["pages"]?.stringValue == "notebook",
                                   onPage: args["deliver"]?.stringValue == "page")
        }
        if tool == .plot {
            let functions = args["functions"]?.arrayValue?.compactMap(\.stringValue).filter { (try? MathExpression($0)) != nil } ?? []
            guard !functions.isEmpty else {
                return .object(["error": .string("None of the functions could be read. Write each as a function of x, like x^2 - 4, 2sin(3x) or e^(-x).")])
            }
            guard !document.isReadOnly else { return .object(["error": .string("This notebook can't be changed.")]) }
            var graph = FunctionGraph(expressions: functions, xMin: args["x_min"]?.doubleValue ?? -5, xMax: args["x_max"]?.doubleValue ?? 5)
            graph.yMin = args["y_min"]?.doubleValue
            graph.yMax = args["y_max"]?.doubleValue
            editor.addGraph(graph)
            append("(\(tool.spoken))", by: .note)
            return .string("The graph of \(functions.joined(separator: ", ")) is on the page, in the middle of what the user sees. It is theirs to move, resize or edit; don't draw it again.")
        }
        if tool == .show || tool == .writeMath || tool == .write,
           let wolframCode = [args["latex"]?.stringValue, args["text"]?.stringValue].compactMap({ $0 }).first(where: Self.looksLikeWolframLanguage) {
            TutorLog.write("Refused Wolfram Language in \(tool.rawValue): \(TutorLog.quote(wolframCode, limit: 200))")
            return .object(["error": .string(Self.wolframLanguageRefusal(computes: computes))])
        }
        if tool == .setAssumptions {
            return setAssumptionsFromTool(args)
        }
        if tool == .wolfram {
            guard let request = args["request"]?.stringValue, !request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return Self.badArguments }
            return await computeWithWolfram(request, replaces: args["replaces"]?.stringValue, onPage: args["deliver"]?.stringValue == "page",
                                            place: args["place"]?.stringValue, x: args["x"]?.doubleValue, y: args["y"]?.doubleValue)
        }
        if tool == .show {
            let latex = args["latex"]?.stringValue ?? "", text = args["text"]?.stringValue ?? ""
            guard let shown = Self.panelTeX(latex: latex, text: text) else { return Self.badArguments }
            if Self.hasDelimiters(latex) || shown.repaired {
                TutorLog.write("show_math TeX needed repair: \(Self.hasDelimiters(latex) ? "delimiters in latex" : "delimiters in text").")
            }
            append(shown.text, by: .shown)
            return .string("Shown in the panel.")
        }
        if frame == nil { _ = await sendPicture(force: true) }
        guard let frame else { return .object(["error": .string("No picture of the page yet.")]) }
        var page = frame.pageID
        func point(_ x: String, _ y: String, on targetPageID: UUID? = nil) -> CGPoint? {
            guard let px = args[x]?.doubleValue, let py = args[y]?.doubleValue else { return nil }
            return frame.point(px, py, on: targetPageID)
        }
        func targetPage(_ x: String, _ y: String) -> UUID {
            guard let px = args[x]?.doubleValue, let py = args[y]?.doubleValue else { return frame.pageID }
            return frame.target(px, py).pageID
        }
        func box() -> CGRect? {
            guard let px = args["x"]?.doubleValue, let py = args["y"]?.doubleValue,
                  let w = args["width"]?.doubleValue, let h = args["height"]?.doubleValue else { return nil }
            page = frame.target(px + w / 2, py + h / 2).pageID
            return CGRect(origin: frame.point(px, py, on: page), size: frame.size(w, h))
        }
        let shape: AgentMark.Shape?
        switch tool {
        case .look, .thinkHard, .plot, .wolfram, .setAssumptions:
            shape = nil
        case .show:
            shape = nil
        case .write, .writeMath:
            guard let raw = args[tool == .write ? "text" : "latex"]?.stringValue, !raw.isEmpty else { return Self.badArguments }
            page = targetPage("x", "y")
            let placed = await placeText(raw, math: tool == .writeMath, place: args["place"]?.stringValue, at: point("x", "y", on: page),
                                         width: args["width"]?.doubleValue, size: args["size"]?.stringValue, frame: frame.scoped(to: page))
            let id = layer.add(placed.shape, on: page)
            append("(\(tool.spoken))", by: .note)
            return .object(["id": .string(id), "placed": .string(placed.landed)])
        case .arrow, .line:
            guard let x1 = args["x1"]?.doubleValue, let y1 = args["y1"]?.doubleValue,
                  let x2 = args["x2"]?.doubleValue, let y2 = args["y2"]?.doubleValue else { return Self.badArguments }
            page = frame.target((x1 + x2) / 2, (y1 + y2) / 2).pageID
            shape = .line(from: frame.point(x1, y1, on: page), to: frame.point(x2, y2, on: page), arrow: tool == .arrow)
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
            guard numbers.count > 2 else { return Self.badArguments }
            page = frame.target(numbers[0], numbers[1]).pageID
            let points = stride(from: 0, to: numbers.count - 1, by: 2).map {
                frame.point(numbers[$0], numbers[$0 + 1], on: page)
            }
            guard points.count > 1 else { return Self.badArguments }
            shape = .path(points)
        case .figure:
            page = targetPage("x", "y")
            guard let placed = await placeFigure(args, frame: frame.scoped(to: page)) else { return Self.badArguments }
            let id = layer.add(placed.shape, on: page)
            append("(\(tool.spoken))", by: .note)
            return .object(["id": .string(id), "placed": .string(placed.landed)])
        case .pointAt:
            guard let x = args["x"]?.doubleValue, let y = args["y"]?.doubleValue else { return Self.badArguments }
            let hit = frame.target(x, y)
            layer.point(at: hit.point, on: hit.pageID)
            return .string("Pointing.")
        case .erase:
            guard let id = args["id"]?.stringValue else { return Self.badArguments }
            return .string(layer.remove(id) ? "Erased \(id)." : "No mark \(id).")
        case .clear:
            layer.clear(undoName: String(localized: "Clear Tutor's Marks"))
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

    /// Saves the picture the tutor would get now, as TutorPicture.jpg beside the log, and checks that a point read off the
    /// picture maps back to the same point on the page.
    func demoPicture() async {
        guard let shot = await picture(), let folder = TutorLog.url?.deletingLastPathComponent() else { return }
        try? shot.jpeg.write(to: folder.appendingPathComponent("TutorPicture.jpg"))
        let frame = shot.frame, pagePoint = CGPoint(x: frame.rect.midX, y: frame.rect.minY + frame.rect.height * 0.25)
        let domFrame = frame.slices.first { $0.pageID == frame.pageID }?.frame ?? CGRect(origin: .zero, size: frame.rect.size)
        let stackPt = CGPoint(x: domFrame.minX + pagePoint.x, y: domFrame.minY + pagePoint.y)
        let size = UIImage(data: shot.jpeg)?.size ?? .zero
        let fit = size.width / frame.stackRect.width, band = frame.strip * size.height
        let x = Double((stackPt.x - frame.stackRect.minX) * fit / size.width * 1000)
        let y = Double((band + (stackPt.y - frame.stackRect.minY) * fit) / size.height * 1000)
        let back = frame.point(x, y, on: frame.pageID)
        TutorLog.write("Picture \(Int(size.width))×\(Int(size.height)), strip \(String(format: "%.3f", frame.strip)); page point \(pagePoint) → picture (\(Int(x)), \(Int(y))) → page \(back).")
    }

    /// Puts one of each kind of mark on the page showing, to look at the layer without a connection.
    func showDemoMarks() {
        isPanelOpen = true
        guard let dom = visible()?.dominant else { return }
        let page = dom.page, rect = dom.visibleRect
        func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height) }
        layer.add(.text("Area: $A = \\pi r^2$, so $A \\approx 12.6$", origin: at(0.1, 0.1), width: rect.width * 0.5, size: 18), on: page.id)
        layer.add(.line(from: at(0.15, 0.3), to: at(0.4, 0.22), arrow: true), on: page.id)
        layer.add(.ellipse(CGRect(origin: at(0.5, 0.3), size: CGSize(width: rect.width * 0.25, height: rect.height * 0.06))), on: page.id)
        layer.add(.highlight(CGRect(origin: at(0.1, 0.45), size: CGSize(width: rect.width * 0.4, height: 22))), on: page.id)
        layer.add(.path((0...40).map { at(0.1 + CGFloat($0) * 0.01, 0.65 - 0.1 * sin(CGFloat($0) / 6)) }), on: page.id)
        layer.point(at: at(0.7, 0.6), on: page.id)
        if LaunchOptions.arguments.contains("-tutorDemoChat") {
            append("Can you just give me the integral of x cos x from 0 to 1?", by: .student)
            // In pieces, as the transcript arrives: missing spaces between whole words go in; a word split in two stays one.
            for piece in ["Integrating by parts, it", "evaluates", "to sine of one plus cos", "ine of one minus one.", "Here is the step", "by step working."] {
                append(piece, by: .tutor)
            }
            append("$$\\int_0^1 x\\cos x\\,dx = \\big[x\\sin x\\big]_0^1 - \\int_0^1 \\sin x\\,dx$$\n$$= \\sin 1 + \\cos 1 - 1 \\approx 0.3818$$", by: .shown)
            append("Want it written under your line?", by: .tutor)
            // As sent in a real session: an aligned block between single dollar signs, over several lines.
            append(Self.delimited("$\\begin{aligned}\nx + y &= 10 \\\\\n5x - 3y &= 5 \\\\\n8x &= 35 \\\\\nx &= \\frac{35}{8} \\\\\ny &= \\frac{45}{8}\n\\end{aligned}$"), by: .shown)
        }
    }

    /// Writes a line of mock handwriting on the page, then places a formula with no position given (it should go under the
    /// line) and one aimed on top of the handwriting (it should be moved down, clear of it).
    func demoPlacement() async {
        isPanelOpen = true
        guard let dom = visible()?.dominant else { return }
        let page = dom.page, rect = dom.visibleRect
        _ = await document.ink(page.id)
        func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height) }
        let base = at(0.15, 0.22), date = Date()
        var strokes: [PKStroke] = []
        for letter in 0..<9 {
            let x0 = base.x + CGFloat(letter) * 20
            let points = (0...12).map { CGPoint(x: x0 + CGFloat($0) * 1.3, y: base.y + sin(CGFloat($0) / 12 * .pi * 2) * 8) }
            strokes.append(AgentMark.stroke(points, ink: PKInk(.pen, color: .black), width: 2, date: date.addingTimeInterval(Double(letter))))
        }
        document.updateInk([page.id: PKDrawing(strokes: strokes)], actionName: "Demo")
        let shown = Frame(pageID: page.id, rect: rect)
        frame = shown
        layer.add(await placeText("x\\sin x - \\int \\sin x\\,dx", math: true, place: nil, at: nil, width: nil, size: nil, frame: shown).shape, on: page.id)
        layer.add(await placeText("\\sin 1 + \\cos 1 - 1", math: true, place: "continue", at: nil, width: nil, size: nil, frame: shown).shape, on: page.id)
        layer.add(await placeText("$a = 3$: add the two lines, then $b = -2$", math: false, place: "right", at: nil, width: nil, size: nil, frame: shown).shape, on: page.id)
        layer.add(await placeText("= 0.3818", math: true, place: "at", at: at(0.2, 0.2), width: nil, size: nil, frame: shown).shape, on: page.id)
        // Every solid as the model would ask for it, small, the cube with three corners labelled.
        func label(_ text: String, _ x: Double, _ y: Double, _ z: Double) -> JSONValue {
            .object(["text": .string(text), "x": .number(x), "y": .number(y), "z": .number(z)])
        }
        for kind in FigureSolid.allCases {
            var args: [String: JSONValue] = ["solid": .object(["kind": .string(kind.rawValue), "width": .number(1), "height": .number(kind == .box ? 0.6 : 1.2), "depth": .number(0.8)]),
                                             "size": .string("small")]
            if kind == .cube {
                args["labels"] = .array([label("$A$", 0, 0, 0), label("$B$", 1, 0, 0), label("$G$", 1, 1, 1)])
            }
            if let placed = await placeFigure(args, frame: shown) {
                layer.add(placed.shape, on: page.id)
                TutorLog.write("Demo \(kind.rawValue): \(placed.landed)")
            }
        }
    }
    #endif

    // MARK: Placing writing

    /// Maths sent as bare TeX, like `\\sin(x)`, is put between dollar signs so it is set as a formula, not shown as typed.
    static func delimited(_ text: String) -> String {
        if text.contains("$") || text.contains("\\(") || text.contains("\\[") { return tidiedTeX(text) }
        if text.contains("\\begin{") { return "$$\(text.replacingOccurrences(of: "\n", with: " "))$$" }
        let looksLikeTeX = text.range(of: #"\\[A-Za-z]+|[_^]\{|[A-Za-z0-9)][_^][A-Za-z0-9({]"#, options: .regularExpression) != nil
        return looksLikeTeX ? "$\(text)$" : text
    }

    /// An environment such as `aligned` runs over several lines, but a formula between single dollar signs has to stay on one
    /// line, so one sent as `$\\begin{aligned} … \\end{aligned}$` showed as typed. It is set as a displayed equation instead,
    /// its line breaks made spaces (its rows are split by `\\\\`, not by line breaks).
    static func tidiedTeX(_ text: String) -> String {
        guard text.contains("\\begin{"),
              let pattern = try? NSRegularExpression(pattern: #"(?<![\\$])\$(?!\$)(\s*\\begin\{[^}]+\}[\s\S]*?\\end\{[^}]+\}\s*)\$(?!\$)"#)
        else { return text }
        var result = text as NSString
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: result.length)).reversed() {
            let body = result.substring(with: match.range(at: 1)).replacingOccurrences(of: "\n", with: " ")
            result = result.replacingCharacters(in: match.range, with: "$$\(body)$$") as NSString
        }
        return enclosedEnvironments(result as String)
    }

    /// An environment left outside every formula, such as one sent as `\\begin{aligned} … \\end{aligned}$$` with its opening
    /// `$$` missing, showed as typed. It is set as a displayed equation, and a stray `$`, `$$`, `\\[` or `\\]` beside it that
    /// belongs to no formula is taken in.
    static func enclosedEnvironments(_ text: String) -> String {
        guard let pattern = try? NSRegularExpression(pattern: #"\\begin\{([^}]+)\}[\s\S]*?\\end\{\1\}"#) else { return text }
        var result = text as NSString
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: result.length)).reversed() {
            let runs = MathRun.find(in: result).filter { !$0.isEscape }
            func covered(_ index: Int) -> Bool { runs.contains { NSLocationInRange(index, $0.range) } }
            guard !covered(match.range.location) else { continue }
            func blank(_ index: Int) -> Bool {
                guard index >= 0, index < result.length, let scalar = Unicode.Scalar(result.character(at: index)) else { return false }
                return CharacterSet.whitespacesAndNewlines.contains(scalar)
            }
            func mark(endingAt end: Int) -> Int {
                for mark in ["$$", "\\[", "$"] {
                    let length = (mark as NSString).length, start = end - length
                    guard start >= 0, result.substring(with: NSRange(location: start, length: length)) == mark,
                          !(start > 0 && result.character(at: start - 1) == 92), !covered(start) else { continue }
                    return length
                }
                return 0
            }
            func mark(startingAt start: Int) -> Int {
                for mark in ["$$", "\\]", "$"] {
                    let length = (mark as NSString).length
                    guard start + length <= result.length, result.substring(with: NSRange(location: start, length: length)) == mark,
                          !covered(start) else { continue }
                    return length
                }
                return 0
            }
            var lower = match.range.location
            while blank(lower - 1) { lower -= 1 }
            let before = mark(endingAt: lower)
            lower = before > 0 ? lower - before : match.range.location
            var upper = NSMaxRange(match.range)
            while blank(upper) { upper += 1 }
            let after = mark(startingAt: upper)
            upper = after > 0 ? upper + after : NSMaxRange(match.range)
            let body = result.substring(with: match.range).replacingOccurrences(of: "\n", with: " ")
            result = result.replacingCharacters(in: NSRange(location: lower, length: upper - lower), with: "$$\(body)$$") as NSString
        }
        return result as String
    }

    /// TeX for formulas of their own, set as displayed equations: each line one equation, an environment such as `aligned`
    /// one equation whole. The model is asked for bare TeX and the app adds every delimiter, because the dollar signs it
    /// sent itself came unpaired often enough to show formulas as typed; any it sends anyway are dropped first.
    static func displayed(_ latex: String) -> String {
        let bare = bareTeX(latex).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bare.isEmpty else { return "" }
        if bare.contains("\\begin{") { return "$$\(bare.replacingOccurrences(of: "\n", with: " "))$$" }
        return bare.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { "$$\($0)$$" }
            .joined(separator: "\n")
    }

    /// What show_math puts in the panel: its words, then its formulas set by the app. Nil when it sent neither.
    /// `repaired` says the words' own formulas needed mending, for the log.
    static func panelTeX(latex: String, text: String) -> (text: String, repaired: Bool)? {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let maths = displayed(latex)
        guard !words.isEmpty || !maths.isEmpty else { return nil }
        let mended = words.isEmpty ? "" : delimited(words)
        let repaired = !words.isEmpty && mended != words && words.contains("$")
        return ([mended, maths].filter { !$0.isEmpty }.joined(separator: "\n"), repaired)
    }

    /// Whether TeX carries math delimiters of its own: `$`, `\\[`, `\\]`, `\\(` or `\\)`, not counting `\\$` or a row
    /// break's spacing such as `\\\\[2pt]`.
    static func hasDelimiters(_ latex: String) -> Bool { bareTeX(latex) != latex }

    /// TeX with every math delimiter taken out: in a formula they mean nothing but where it starts and ends.
    static func bareTeX(_ latex: String) -> String {
        let units = Array(latex.utf16)
        var kept: [UInt16] = [], index = 0
        let slash: UInt16 = 92, dollar: UInt16 = 36
        while index < units.count {
            let unit = units[index]
            if unit == slash, index + 1 < units.count {
                let next = units[index + 1]
                // A command or escaped character goes through whole: \\, \$, \{, \alpha.
                if next == 40 || next == 41 || next == 91 || next == 93 { index += 2; continue }   // \( \) \[ \]
                kept.append(unit); kept.append(next); index += 2; continue
            }
            if unit == dollar { index += 1; continue }
            kept.append(unit)
            index += 1
        }
        return String(utf16CodeUnits: kept, count: kept.count)
    }

    /// How writing sits against the user's own: on its own line below it, beside it on the right, carrying on its line, or at a point.
    enum Placement: String { case below, right, `continue`, at }

    /// Where writing goes. The model says how it relates to the user's writing, and may point at which writing it means;
    /// the app finds the exact spot, on free space, so it never covers the user's ink, their text boxes or its own marks.
    /// Without a point it is about the boxed area if there is one, else the user's latest line. Sized like their handwriting.
    private func placeText(_ raw: String, math: Bool, place asked: String?, at point: CGPoint?, width askedWidth: Double?,
                           size askedSize: String?, frame: Frame) async -> (shape: AgentMark.Shape, landed: String) {
        let pageID = frame.pageID
        let pageSize = document.pages.first { $0.id == pageID }?.size ?? CGSize(width: frame.rect.maxX, height: frame.rect.maxY)
        let ink = await document.ink(pageID)
        let strokes = ink.strokes
        var place = asked.flatMap { Placement(rawValue: $0.lowercased()) } ?? (point == nil ? .below : .at)
        if place == .at, point == nil { place = .below }
        let boxed = focus.flatMap { $0.pageID == pageID ? $0.rect : nil }
        // The writing it is about.
        let seed = place == .at ? nil : point.flatMap { Self.stroke(near: $0, in: strokes) }
        let line = seed.map { Self.line(from: $0, among: strokes) } ?? Self.latestLine(of: strokes, within: frame.rect)
        let size: CGFloat = switch askedSize {
        case "small": 14
        case "medium": 18
        case "large": 26
        default: TutorSettings.textSize.points ?? line.map { min(max($0.letterHeight * 1.25, 14), 28) } ?? 18
        }
        let obstacles = obstacles(on: pageID, strokes: strokes)
        // A boxed area can be narrow; the writing may still use the width of what's showing.
        let room = visible()?.slices.first(where: { $0.page.id == pageID })?.visibleRect ?? frame.rect
        let limit = min(max(frame.rect.width, room.width) * 0.9, pageSize.width - 16)
        let display = math ? Self.displayed(raw) : Self.delimited(raw)

        func text(_ string: String, from start: CGPoint, within maxWidth: CGFloat) -> AgentMark.Shape {
            let box = AgentMark.box(string, size: size)
            let width = askedWidth.map { min(max($0 / 1000 * frame.stackRect.width, 40), maxWidth) } ?? max(box.naturalWidth(limit: maxWidth), 40)
            let height = box.height(width: width)
            let origin = Self.freeSpot(for: CGSize(width: width, height: height), from: start, avoiding: obstacles, page: pageSize)
            return .text(string, origin: origin, width: width, size: size)
        }
        func below(_ note: String) -> (AgentMark.Shape, String) {
            let reference = seed == nil ? (boxed ?? line?.rect) : line?.rect
            let start = reference.map { CGPoint(x: $0.minX, y: $0.maxY + size * 0.6) }
                ?? CGPoint(x: frame.rect.minX + frame.rect.width * 0.08, y: frame.rect.minY + frame.rect.height * 0.3)
            return (text(display, from: start, within: limit), note)
        }

        switch place {
        case .at:
            return (text(display, from: point!, within: limit), "at the point given, moved down only if it would have covered writing")
        case .below:
            return below("below the writing, on its own line")
        case .continue:
            guard let line else { return below("below: there was no line of theirs to continue") }
            let string = math ? "$\(raw.trimmingCharacters(in: .whitespacesAndNewlines))$" : display
            let box = AgentMark.box(string, size: size)
            let x = line.rect.maxX + max(size * 0.5, 10)
            let width = box.naturalWidth(limit: pageSize.width)
            let height = box.height(width: width)
            let spot = CGRect(x: x, y: line.rect.midY - height / 2, width: width, height: height)
            guard spot.maxX <= pageSize.width - 8, !obstacles.contains(where: { $0.intersects(spot.insetBy(dx: -3, dy: -3)) }) else {
                return below("below: there was no room to continue their line")
            }
            return (.text(string, origin: spot.origin, width: width, size: size), "continuing their line")
        case .right:
            let reference = seed.map { _ in Self.block(around: line!, in: strokes) } ?? boxed ?? line.map { Self.block(around: $0, in: strokes) }
            guard let reference else { return below("below: there was no writing to go beside") }
            let x = reference.maxX + size * 1.2
            let space = pageSize.width - 8 - x
            guard space >= 140 else { return below("below: there was no room on the right") }
            return (text(display, from: CGPoint(x: x, y: reference.minY), within: space), "to the right of the writing")
        }
    }

    /// What new marks must not cover on a page: the user's ink, their text boxes and pictures, and the assistant's own marks.
    private func obstacles(on pageID: UUID, strokes: [PKStroke]) -> [CGRect] {
        var obstacles = strokes.map(\.renderBounds)
        if let page = document.pages.first(where: { $0.id == pageID }) {
            obstacles += page.items.map { CGRect(x: $0.center.x - $0.size.width / 2, y: $0.center.y - $0.size.height / 2, width: $0.size.width, height: $0.size.height) }
        }
        return obstacles + layer.marks(on: pageID).compactMap(\.bounds)
    }

    /// A figure drawn in its own square, 0 to 100 across and down, scaled to the size asked for and put on free space
    /// below, beside or at the writing, like text.
    private func placeFigure(_ args: [String: JSONValue], frame: Frame) async -> (shape: AgentMark.Shape, landed: String)? {
        func pairs(_ value: JSONValue?) -> [CGPoint] {
            let numbers = value?.arrayValue?.compactMap(\.doubleValue) ?? []
            return stride(from: 0, to: numbers.count - 1, by: 2).map { CGPoint(x: numbers[$0], y: numbers[$0 + 1]) }
        }
        func stroke(_ object: [String: JSONValue], _ points: [CGPoint]) -> AgentMark.FigureStroke? {
            guard points.count > 1 else { return nil }
            var points = points
            if object["closed"]?.boolValue == true, let first = points.first { points.append(first) }
            return AgentMark.FigureStroke(points: points, dashed: object["dashed"]?.boolValue ?? false, arrow: object["arrow"]?.boolValue ?? false)
        }
        // A solid by name, drawn by the app; its projection also places 3D lines and labels.
        let solidArgs = args["solid"]?.objectValue
        let solid = solidArgs?["kind"]?.stringValue.flatMap { FigureSolid(rawValue: $0.lowercased()) }
        let solidWidth = max(solidArgs?["width"]?.doubleValue ?? 1, 0.01)
        let project = solid?.projection(width: solidWidth) ?? FigureSolid.oblique
        var rawStrokes = solid?.strokes(width: solidWidth, height: max(solidArgs?["height"]?.doubleValue ?? 1, 0.01),
                                        depth: max(solidArgs?["depth"]?.doubleValue ?? 1, 0.01)) ?? []
        for item in args["strokes3d"]?.arrayValue ?? [] {
            guard let object = item.objectValue else { continue }
            let numbers = object["points"]?.arrayValue?.compactMap(\.doubleValue) ?? []
            let points = stride(from: 0, to: numbers.count - 2, by: 3).map { project(numbers[$0], numbers[$0 + 1], numbers[$0 + 2]) }
            if let line = stroke(object, points) { rawStrokes.append(line) }
        }
        let inSpace = !rawStrokes.isEmpty
        for item in args["strokes"]?.arrayValue ?? [] {
            guard let object = item.objectValue, let line = stroke(object, pairs(object["points"])) else { continue }
            rawStrokes.append(line)
        }
        guard !rawStrokes.isEmpty else { return nil }
        let rawLabels: [(text: String, at: CGPoint)] = (args["labels"]?.arrayValue ?? []).compactMap { item in
            guard let object = item.objectValue, let text = object["text"]?.stringValue, !text.isEmpty,
                  let x = object["x"]?.doubleValue, let y = object["y"]?.doubleValue else { return nil }
            let at = inSpace ? project(x, y, object["z"]?.doubleValue ?? 0) : CGPoint(x: x, y: y)
            return (Self.delimited(text), at)
        }
        let side: CGFloat = switch args["size"]?.stringValue {
        case "small": 130
        case "large": 320
        default: 210
        }
        let labelSize = min(max(side / 13, 13), 20)
        // The figure's own extent, labels' anchors included, scaled so its longer side is `side`.
        let all = rawStrokes.flatMap(\.points) + rawLabels.map(\.at)
        let minX = all.map(\.x).min()!, maxX = all.map(\.x).max()!, minY = all.map(\.y).min()!, maxY = all.map(\.y).max()!
        let scale = side / max(maxX - minX, maxY - minY, 1)
        func local(_ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - minX) * scale, y: (p.y - minY) * scale) }
        var strokes = rawStrokes.map { AgentMark.FigureStroke(points: $0.points.map(local), dashed: $0.dashed, arrow: $0.arrow) }
        // In 3D a label names a point, such as a vertex, so it is set just outside the figure from that point.
        let figureCentre = local(CGPoint(x: (minX + maxX) / 2, y: (minY + maxY) / 2))
        var labels = rawLabels.map { label -> AgentMark.FigureLabel in
            let box = AgentMark.box(label.text, size: labelSize)
            let width = max(box.naturalWidth(limit: side), 10)
            var center = local(label.at)
            if inSpace {
                let dx = center.x - figureCentre.x, dy = center.y - figureCentre.y, length = max(hypot(dx, dy), 1)
                center = CGPoint(x: center.x + dx / length * labelSize * 0.9, y: center.y + dy / length * labelSize * 0.9)
            }
            return AgentMark.FigureLabel(text: label.text, origin: CGPoint(x: center.x - width / 2, y: center.y - box.height(width: width) / 2),
                                         width: width, size: labelSize)
        }
        // Its box, labels hanging over the edge included.
        let extent = (strokes.flatMap(\.points).map { CGRect(origin: $0, size: .zero) } + labels.map(\.rect))
            .reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -AgentMark.lineWidth, dy: -AgentMark.lineWidth)

        let pageID = frame.pageID
        let pageSize = document.pages.first { $0.id == pageID }?.size ?? CGSize(width: frame.rect.maxX, height: frame.rect.maxY)
        let ink = await document.ink(pageID)
        let obstacles = obstacles(on: pageID, strokes: ink.strokes)
        let point: CGPoint? = {
            guard let x = args["x"]?.doubleValue, let y = args["y"]?.doubleValue else { return nil }
            return frame.point(x, y, on: pageID)
        }()
        var place = args["place"]?.stringValue.flatMap { Placement(rawValue: $0.lowercased()) } ?? (point == nil ? .below : .at)
        if place == .at, point == nil { place = .below }
        if place == .continue { place = .right }
        let boxed = focus.flatMap { $0.pageID == pageID ? $0.rect : nil }
        let seed = place == .at ? nil : point.flatMap { Self.stroke(near: $0, in: ink.strokes) }
        let line = seed.map { Self.line(from: $0, among: ink.strokes) } ?? Self.latestLine(of: ink.strokes, within: frame.rect)
        let beside = seed == nil ? (boxed ?? line.map { Self.block(around: $0, in: ink.strokes) }) : line.map { Self.block(around: $0, in: ink.strokes) }
        var start: CGPoint
        var landed: String
        switch place {
        case .at:
            start = point!
            landed = "at the point given, moved down only if it would have covered writing"
        case .right where beside != nil:
            let reference = beside!
            start = CGPoint(x: reference.maxX + 24, y: reference.minY)
            landed = "to the right of the writing"
            if start.x + extent.width > pageSize.width - 8 {
                start = CGPoint(x: reference.minX, y: reference.maxY + 16)
                landed = "below the writing: there was no room on the right"
            }
        default:
            let reference = seed == nil ? (boxed ?? line?.rect) : line?.rect
            start = reference.map { CGPoint(x: $0.minX, y: $0.maxY + 16) }
                ?? CGPoint(x: frame.rect.minX + frame.rect.width * 0.08, y: frame.rect.minY + frame.rect.height * 0.3)
            landed = "below the writing"
        }
        let origin = Self.freeSpot(for: extent.size, from: start, avoiding: obstacles, page: pageSize)
        let shift = CGSize(width: origin.x - extent.minX, height: origin.y - extent.minY)
        func moved(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x + shift.width, y: p.y + shift.height) }
        strokes = strokes.map { AgentMark.FigureStroke(points: $0.points.map(moved), dashed: $0.dashed, arrow: $0.arrow) }
        labels = labels.map { AgentMark.FigureLabel(text: $0.text, origin: moved($0.origin), width: $0.width, size: $0.size) }
        let drawn = solid.map { "a \($0.rawValue) drawn by the app" + ($0.isRound ? ", seen from a little above" : " in oblique projection, front face square-on, depth going up and to the right at 30 degrees, hidden edges dashed") }
            ?? "your lines as given"
        return (.figure(strokes: strokes, labels: labels), "\(drawn), \(landed)")
    }

    /// The line the user wrote last on the part of the page showing: the newest stroke and the strokes beside it.
    static func latestLine(of strokes: [PKStroke], within visible: CGRect) -> (rect: CGRect, letterHeight: CGFloat)? {
        let shown = strokes.filter { $0.renderBounds.intersects(visible) }
        guard let newest = shown.max(by: { $0.path.creationDate < $1.path.creationDate }) else { return nil }
        return line(from: newest, among: shown)
    }

    /// The stroke nearest a point, if one is within a fingertip of it.
    static func stroke(near point: CGPoint, in strokes: [PKStroke]) -> PKStroke? {
        func distance(_ rect: CGRect) -> CGFloat {
            hypot(max(rect.minX - point.x, 0, point.x - rect.maxX), max(rect.minY - point.y, 0, point.y - rect.maxY))
        }
        return strokes.filter { distance($0.renderBounds) < 30 }.min { distance($0.renderBounds) < distance($1.renderBounds) }
    }

    /// The lines of writing next to a line, as one block: lines just above or below it that overlap it across the page,
    /// like the rows of a system of equations.
    static func block(around line: (rect: CGRect, letterHeight: CGFloat), in strokes: [PKStroke]) -> CGRect {
        let gap = max(line.letterHeight, 8) * 1.6
        var block = line.rect
        var grew = true
        while grew {
            grew = false
            for stroke in strokes {
                let bounds = stroke.renderBounds
                guard !block.contains(bounds), block.height < line.rect.height * 14,
                      bounds.minY < block.maxY + gap, bounds.maxY > block.minY - gap,
                      bounds.minX < block.maxX + gap, bounds.maxX > block.minX - gap else { continue }
                block = block.union(bounds)
                grew = true
            }
        }
        return block
    }

    /// A line of writing: a stroke and the strokes beside it.
    static func line(from seed: PKStroke, among shown: [PKStroke]) -> (rect: CGRect, letterHeight: CGFloat) {
        var line = seed.renderBounds
        var members = [seed.renderBounds]
        var grew = true
        while grew {
            grew = false
            for stroke in shown {
                let bounds = stroke.renderBounds
                guard !members.contains(bounds) else { continue }
                let overlap = min(bounds.maxY, line.maxY) - max(bounds.minY, line.minY)
                // Beside the line: most of the stroke's height is within it, and it isn't far off to the side.
                guard overlap > min(bounds.height, line.height) * 0.5,
                      bounds.minX < line.maxX + line.height * 3, bounds.maxX > line.minX - line.height * 3 else { continue }
                line = line.union(bounds)
                members.append(bounds)
                grew = true
            }
        }
        let heights = members.map(\.height).sorted()
        return (line, heights[heights.count / 2])
    }

    /// The first place at or below `start` where a box of `size` covers nothing, kept on the page.
    static func freeSpot(for size: CGSize, from start: CGPoint, avoiding obstacles: [CGRect], page: CGSize) -> CGPoint {
        let margin: CGFloat = 8
        let firstX = min(max(start.x, margin), max(page.width - size.width - margin, margin))
        /// Going down from `start` at one x, the first place that covers nothing, if the page has one.
        func down(from x: CGFloat) -> (spot: CGPoint?, stop: CGFloat) {
            var origin = CGPoint(x: x, y: max(start.y, margin))
            for _ in 0..<80 {
                let room = CGRect(origin: origin, size: size).insetBy(dx: -6, dy: -6)
                let hits = obstacles.filter { $0.intersects(room) }
                guard let lowest = hits.map(\.maxY).max() else { return (origin, origin.y) }
                origin.y = lowest + margin
                if origin.y + size.height > page.height - margin { break }
            }
            return (nil, origin.y)
        }
        let first = down(from: firstX)
        if let spot = first.spot { return spot }
        // No room below: try columns further right, then back from the left, before pinning it to the bottom.
        let step = max(size.width / 2, 40)
        let columns = stride(from: firstX + step, through: page.width - size.width - margin, by: step).map { $0 }
            + stride(from: margin, to: firstX, by: step).map { $0 }
        for x in columns {
            if let spot = down(from: x).spot { return spot }
        }
        return CGPoint(x: firstX, y: min(first.stop, max(page.height - size.height - margin, margin)))
    }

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
            for (pageID, marks) in kept where marks.contains(where: \.hasInk) {
                inks[pageID] = await document.ink(pageID)
            }
            // Every stroke kept has a stamp of its own, so each mark is recorded as one shape a tap picks up whole, labels and all.
            var date = Date()
            let name = String(localized: "Keep Tutor's Marks")
            let undo = document.undoManager
            undo.beginUndoGrouping()
            var inkChanges: [UUID: PKDrawing] = [:]
            var shapes: [UUID: [ShapeRecord]] = [:]
            for (pageID, marks) in kept {
                let labels = marks.map(\.items)
                let items = labels.flatMap { $0 }
                if !items.isEmpty { document.updateItems(onPage: pageID, actionName: name) { $0.append(contentsOf: items) } }
                var strokes: [PKStroke] = [], records: [ShapeRecord] = []
                for (mark, labels) in zip(marks, labels) where mark.hasInk {
                    let drawn = mark.strokes(at: date)
                    date = date.addingTimeInterval(0.001 * Double(drawn.count))
                    strokes += drawn
                    if !drawn.isEmpty { records.append(ShapeRecord(kind: .figure, strokes: drawn.map(\.path.creationDate), items: labels.map(\.id))) }
                }
                if !strokes.isEmpty, let ink = document.loadedInk(pageID) ?? inks[pageID] {
                    inkChanges[pageID] = PKDrawing(strokes: ink.strokes + strokes)
                    shapes[pageID] = records
                }
            }
            if !inkChanges.isEmpty, document.updateInk(inkChanges, actionName: name) {
                for (pageID, records) in shapes { document.updatePage(pageID, actionName: name) { $0.shapes += records } }
            }
            // Undoing Keep takes the ink away and puts the red marks back, to be moved, kept or dismissed again.
            layer.recordUndo(name, before: kept)
            undo.endUndoGrouping()
            undo.setActionName(name)
        }
    }

    func dismissMarks() {
        layer.clear(undoName: String(localized: "Dismiss Tutor's Marks"))
    }

    // MARK: Transcript

    /// Kept in the notebook's package, one Markdown file a session.
    private func saveTranscript() {
        let spoken = lines
        guard spoken.contains(where: { $0.speaker != .note }), let startedAt else { return }
        let stamp = startedAt.formatted(.iso8601.year().month().day().dateSeparator(.dash).time(includingFractionalSeconds: false).timeSeparator(.omitted))
        let name = TutorSettings.style.title
        var text = "# \(name) session, \(startedAt.formatted(date: .long, time: .shortened))\n\n"
        text += "Notebook: \(document.title)\n\n"
        for line in spoken {
            switch line.speaker {
            case .student: text += "**You:** \(line.text)\n\n"
            case .tutor: text += "**\(name):** \(line.text)\n\n"
            case .note: text += "*\(line.text)*\n\n"
            case .shown: text += "\(line.text)\n\n"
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
        case show = "show_math"
        case write = "write_text"
        case writeMath = "write_math"
        case arrow = "draw_arrow"
        case line = "draw_line"
        case ellipse = "draw_ellipse"
        case rectangle = "draw_rectangle"
        case highlight = "highlight"
        case path = "draw_path"
        case figure = "draw_figure"
        case pointAt = "point_at"
        case erase = "erase_mark"
        case clear = "clear_marks"
        case thinkHard = "think_hard"
        case plot = "plot_graph"
        case wolfram = "run_wolfram"
        case setAssumptions = "set_assumptions"

        var spoken: String {
            switch self {
            case .look: "looked at the page"
            case .show: "showed it in the panel"
            case .write: "wrote on the page"
            case .writeMath: "wrote maths on the page"
            case .arrow: "drew an arrow"
            case .line: "drew a line"
            case .ellipse: "circled something"
            case .rectangle: "drew a box"
            case .highlight: "highlighted something"
            case .path: "drew a sketch"
            case .figure: "drew a figure"
            case .pointAt: "pointed"
            case .erase: "erased a mark"
            case .clear: "cleared its marks"
            case .thinkHard: "thought it through"
            case .plot: "drew a graph"
            case .wolfram: "worked it out with Wolfram"
            case .setAssumptions: "updated assumptions"
            }
        }
    }

    private func setup() -> JSONValue {
        let model = TutorSettings.liveModel
        let thinking = TutorSettings.geminiLiveThinkingLevel
        var generationConfig: [String: JSONValue] = [
            "responseModalities": .array([.string("AUDIO")]),
            "speechConfig": .object(["voiceConfig": .object(["prebuiltVoiceConfig": .object(["voiceName": .string(TutorSettings.liveVoice)])])]),
        ]
        // The live model stays quick at MINIMAL by default: when set higher, it can stop calling tools, and Gemini refuses
        // BLOCKING tool declarations on a thinking live connection.
        if TutorSettings.liveModelSupportsThinkingLevel(model), let level = thinking.apiLevel {
            generationConfig["thinkingConfig"] = .object(["thinkingLevel": .string(level)])
        }
        let blocking = TutorSettings.liveProvider != .gemini || thinking == .minimal
        let setup: [String: JSONValue] = [
            "model": .string(model),
            "generationConfig": .object(generationConfig),
            "systemInstruction": .object(["parts": .array([.object(["text": .string(Self.instructions(for: TutorSettings.style, thinksHarder: thinks, computes: computes))])])]),
            "tools": .array([.object(["functionDeclarations": .array(declarations(blocking: blocking))])]),
            "inputAudioTranscription": .object([:]),
            "outputAudioTranscription": .object([:]),
            "contextWindowCompression": .object(["slidingWindow": .object([:])]),
            "sessionResumption": .object(resumeHandle.map { ["handle": .string($0)] } ?? [:]),
        ]
        return .object(setup)
    }

    private func declarations(blocking: Bool = true) -> [JSONValue] {
        func number(_ about: String) -> JSONValue { .object(["type": .string("NUMBER"), "description": .string(about)]) }
        func declare(_ tool: Tool, _ about: String, _ properties: [String: JSONValue] = [:], required: [String] = []) -> JSONValue {
            var declaration: [String: JSONValue] = [
                "name": .string(tool.rawValue),
                "description": .string(about),
            ]
            // Blocking keeps the model's turn going after the answer; a non-blocking tool's answer started a second
            // turn, in which the model said again what it had just said. Gemini rejects BLOCKING when thinking > MINIMAL.
            if blocking { declaration["behavior"] = .string("BLOCKING") }
            if !properties.isEmpty {
                declaration["parameters"] = .object(["type": .string("OBJECT"), "properties": .object(properties),
                                                     "required": .array(required.map { .string($0) })])
            }
            return .object(declaration)
        }
        let box: [String: JSONValue] = ["x": number("Left edge, 0 to 1000 across the picture."), "y": number("Top edge, 0 to 1000 down the picture."),
                                        "width": number("Width, 0 to 1000."), "height": number("Height, 0 to 1000.")]
        let place: JSONValue = .object(["type": .string("STRING"),
                                        "enum": .array([.string("below"), .string("right"), .string("continue"), .string("at")]),
                                        "description": .string("Where it goes against the user's writing: below it, to its right, continuing their line, or at x, y. Continuing after an equals sign, the formula must equal the whole left side, with every factor in front kept.")])
        let ends: [String: JSONValue] = ["x1": number("Start x, 0 to 1000."), "y1": number("Start y, 0 to 1000."),
                                         "x2": number("End x, 0 to 1000."), "y2": number("End y, 0 to 1000.")]
        return [
            declare(.look, "Get a fresh picture of the part of the page the student is looking at. Call it before talking about the page if it may have changed."),
            declare(.show, "Show maths in your panel for the user to read; this does not touch the page. Put the formulas in latex, bare TeX with no dollar signs: the app sets each line as a displayed equation. Put any words in text.",
                    ["latex": .object(["type": .string("STRING"), "description": .string("The formulas in TeX, without dollar signs, \\[ or \\(: one step per line, the final result last, or one \\begin{aligned} … \\end{aligned} block for aligned steps.")]),
                     "text": .object(["type": .string("STRING"), "description": .string("Optional. A sentence or two of words shown above the formulas; a symbol in it may go between single dollar signs, like $m$. The user reads it: don't also say it aloud.")])]),
            declare(.writeMath, "Write a formula on the page in red, only when the user asks for it on the page. Placed on free space below, to the right of, or continuing the user's writing, never over it. Returns the mark's id and where it went.",
                    ["latex": .object(["type": .string("STRING"), "description": .string("The formula in TeX, without dollar signs.")]),
                     "place": place,
                     "x": number("Optional. With place at: the left edge. Otherwise a point on the writing it is about. 0 to 1000 across the picture."),
                     "y": number("Optional. With place at: the top edge. Otherwise a point on the writing it is about. 0 to 1000 down the picture."),
                     "size": .object(["type": .string("STRING"), "enum": .array([.string("small"), .string("medium"), .string("large")]),
                                      "description": .string("Optional. By default it matches the user's handwriting.")])],
                    required: ["latex"]),
            declare(.write, "Write words on the page in red, with any maths in TeX between dollar signs, like $\\frac{a}{b}$. Only when the user asks for it on the page. Placed like write_math. Returns the mark's id and where it went.",
                    ["text": .object(["type": .string("STRING"), "description": .string("What to write. Plain text, no Markdown. One step per line; for anything longer, a short title line, paragraphs separated by a blank line, and each key equation on its own line as $$…$$.")]),
                     "place": place,
                     "x": number("Optional. With place at: the left edge. Otherwise a point on the writing it is about. 0 to 1000 across the picture."),
                     "y": number("Optional. With place at: the top edge. Otherwise a point on the writing it is about. 0 to 1000 down the picture."),
                     "width": number("Optional. Width to wrap within, 0 to 1000."),
                     "size": .object(["type": .string("STRING"), "enum": .array([.string("small"), .string("medium"), .string("large")]),
                                      "description": .string("Optional. By default it matches the user's handwriting.")])],
                    required: ["text"]),
            declare(.arrow, "Draw an arrow pointing from the start to the end.", ends, required: ["x1", "y1", "x2", "y2"]),
            declare(.line, "Draw a straight line.", ends, required: ["x1", "y1", "x2", "y2"]),
            declare(.ellipse, "Circle something: an ellipse inside the box.", box, required: ["x", "y", "width", "height"]),
            declare(.rectangle, "Draw a box.", box, required: ["x", "y", "width", "height"]),
            declare(.highlight, "Highlight an area in yellow, like a highlighter over words.", box, required: ["x", "y", "width", "height"]),
            declare(.path, "Draw a freehand line through points, for a sketch or a graph.",
                    ["points": .object(["type": .string("ARRAY"), "items": .object(["type": .string("NUMBER")]),
                                        "description": .string("Flat list x1, y1, x2, y2, … each 0 to 1000.")])],
                    required: ["points"]),
            declare(.figure, "Draw a figure or diagram on the page in red; the app scales it and places it on free space like write_math, never over the user's writing. For a solid, give solid: the app draws it correctly, hidden edges dashed. For other 3D figures (axes, vectors, a solid with extra lines) use strokes3d in the solid's space: x right, y up, z back into the page. For flat figures (graphs, free-body diagrams, circuits, constructions) use strokes in a square 0 to 100 across and down, y down. Labels name points in the same space as the lines. Returns the mark's id and what was drawn where.",
                    ["solid": .object(["type": .string("OBJECT"), "description": .string("Optional. A solid drawn by the app. It fills x 0 to width, y 0 to height, z 0 to depth."),
                                       "properties": .object([
                                           "kind": .object(["type": .string("STRING"), "enum": .array(FigureSolid.allCases.map { .string($0.rawValue) })]),
                                           "width": number("Optional, default 1. For a cylinder, cone or sphere, the diameter."),
                                           "height": number("Optional, default 1. Ignored for a cube."),
                                           "depth": number("Optional, default 1. Ignored for a cube and round solids."),
                                       ]), "required": .array([.string("kind")])]),
                     "strokes3d": .object(["type": .string("ARRAY"), "description": .string("Optional. Lines in 3D, drawn in the same projection as the solid."),
                                           "items": .object(["type": .string("OBJECT"), "properties": .object([
                                              "points": .object(["type": .string("ARRAY"), "items": .object(["type": .string("NUMBER")]),
                                                                 "description": .string("Flat list x1, y1, z1, x2, y2, z2, …")]),
                                              "closed": .object(["type": .string("BOOLEAN")]),
                                              "dashed": .object(["type": .string("BOOLEAN")]),
                                              "arrow": .object(["type": .string("BOOLEAN")]),
                                           ]), "required": .array([.string("points")])])]),
                     "strokes": .object(["type": .string("ARRAY"), "description": .string("Optional. Flat lines, in a square 0 to 100 across and down."),
                                         "items": .object(["type": .string("OBJECT"), "properties": .object([
                                            "points": .object(["type": .string("ARRAY"), "items": .object(["type": .string("NUMBER")]),
                                                               "description": .string("Flat list x1, y1, x2, y2, … in the figure's square, 0 to 100; enough points that curves look smooth.")]),
                                            "closed": .object(["type": .string("BOOLEAN"), "description": .string("Optional. Joins the last point back to the first.")]),
                                            "dashed": .object(["type": .string("BOOLEAN"), "description": .string("Optional. Dashed, for hidden edges or guide lines.")]),
                                            "arrow": .object(["type": .string("BOOLEAN"), "description": .string("Optional. An arrowhead at the last point.")]),
                                         ]), "required": .array([.string("points")])])]),
                     "labels": .object(["type": .string("ARRAY"), "description": .string("Optional. Short labels, TeX between dollar signs. With a solid or strokes3d a label names a 3D point, such as a vertex, and sits just outside the figure there; otherwise it is centred on its flat point."),
                                        "items": .object(["type": .string("OBJECT"), "properties": .object([
                                            "text": .object(["type": .string("STRING")]), "x": number("Across."), "y": number("Up in 3D, down when flat."),
                                            "z": number("Optional. Back into the page, in 3D."),
                                        ]), "required": .array([.string("text"), .string("x"), .string("y")])])]),
                     "place": .object(["type": .string("STRING"), "enum": .array([.string("below"), .string("right"), .string("at")]),
                                       "description": .string("Optional. Below the writing it is about, to its right, or at x, y.")]),
                     "x": number("Optional. With place at: the left edge. Otherwise a point on the writing it is about. 0 to 1000 across the picture."),
                     "y": number("Optional. With place at: the top edge. Otherwise a point on the writing it is about. 0 to 1000 down the picture."),
                     "size": .object(["type": .string("STRING"), "enum": .array([.string("small"), .string("medium"), .string("large")]),
                                      "description": .string("Optional. Medium by default.")])],
                    required: []),
            declare(.pointAt, "Point at a spot for a few seconds, without leaving a mark.",
                    ["x": number("0 to 1000 across."), "y": number("0 to 1000 down.")], required: ["x", "y"]),
            declare(.erase, "Erase one of your marks by its id.", ["id": .object(["type": .string("STRING")])], required: ["id"]),
            declare(.clear, "Erase all of your marks."),
            declare(.plot, "Put a graph of one or more functions of x on the page, when the user asks for a graph, plot or sketch of a function. It is a real graph the user keeps, moves and edits, not a red mark."
                    + (computes ? " For a curve that isn't y as a function of x (implicit, parametric, polar), a solution of a differential equation, a contour, density, region, vector-field, stream or complex plot, a 3D plot, or anything these functions can't write, use run_wolfram instead." : ""),
                    ["functions": .object(["type": .string("ARRAY"), "items": .object(["type": .string("STRING")]),
                                           "description": .string("Each a function of x in calculator form: x^2 - 4, 2sin(3x), sqrt(x), |x|, e^(-x), ln(x); a name is allowed, as in g(x) = x - 2.")]),
                     "x_min": number("Optional. Left end of x; -5 by default."), "x_max": number("Optional. Right end of x; 5 by default."),
                     "y_min": number("Optional. Bottom of y; fitted to the curves by default."), "y_max": number("Optional. Top of y.")],
                    required: ["functions"]),
            declare(.setAssumptions, "Save or remove domain assumptions (like m > 0 or n in Z) for the current page or whole notebook so Wolfram and checks reuse them automatically.",
                    ["scope": .object(["type": .string("STRING"), "enum": .array([.string("page"), .string("notebook")]),
                                        "description": .string("Whether these apply to the current page or the whole notebook.")]),
                     "add": .object(["type": .string("ARRAY"),
                                     "items": .object(["type": .string("OBJECT"),
                                                       "properties": .object([
                                                           "label": .object(["type": .string("STRING"), "description": .string("TeX without dollar signs, e.g. \"m > 0\" or \"n \\\\in \\\\mathbb{Z}\".")]),
                                                           "wolfram": .object(["type": .string("STRING"), "description": .string("Wolfram Language predicate, e.g. \"m > 0\" or \"Element[n, Integers]\".")]),
                                                       ]),
                                                       "required": .array([.string("label"), .string("wolfram")])]),
                                     "description": .string("Domain predicates to add.")]),
                     "remove": .object(["type": .string("ARRAY"), "items": .object(["type": .string("STRING")]),
                                        "description": .string("Optional labels or Wolfram predicates to remove.")])],
                    required: ["scope"]),
        ] + (computes ? [
            declare(.wolfram, "Have the Wolfram Engine on the user's Mac compute or plot something, when the user asks for Wolfram, for a graph plot_graph can't draw, or for a 3D plot. Call it in the same turn you say you will. You don't write the code: a stronger model reads the page and your request, writes the code and runs it, and the app puts the result, with its code attached, where deliver says; a plot always goes on the page, as a graph the user keeps. Takes some seconds. Returns the result, or why there is none.",
                    ["request": .object(["type": .string("STRING"), "description": .string("What to compute, in words: what the user asked for, as they put it, and which of their writing it is about, such as \"the integral on their last line, finishing it after their equals sign\", with any choice they made, such as an assumption or the form of the result. Not Wolfram Language.")]),
                     "replaces": .object(["type": .string("STRING"), "description": .string("Optional. The id of a Wolfram result on the page the user handed you, to change it where it is instead of adding a new one.")]),
                     "deliver": .object(["type": .string("STRING"), "enum": .array([.string("panel"), .string("page")]),
                                         "description": .string("Where the result goes: page when the user wants it in the note, panel otherwise.")]),
                     "place": place,
                     "x": number("Optional, with deliver page. A point on the writing it is about, as for write_math."),
                     "y": number("Optional, with deliver page. As for write_math.")],
                    required: ["request", "deliver"]),
        ] : []) + (thinks ? [
            declare(.thinkHard, "Hand a question to a stronger model that thinks it through at length. Takes up to a minute or two. The app puts its full answer where deliver says, by itself: you get back only a short summary, and you don't show or write the answer again.",
                    ["question": .object(["type": .string("STRING"), "description": .string("The question, complete and self-contained, as the user means it.")]),
                     "deliver": .object(["type": .string("STRING"), "enum": .array([.string("panel"), .string("page")]),
                                         "description": .string("Where the answer goes: page when the user asked for it in the note, on the page, written down or written out; panel otherwise.")]),
                     "context": .object(["type": .string("STRING"), "description": .string("Optional. What from the conversation or the page the answer depends on: notation, conventions, what the user has written, what was said before.")]),
                     "pages": .object(["type": .string("STRING"), "enum": .array([.string("screen"), .string("notebook")]),
                                       "description": .string("Optional. screen (the default) sends the part of the page on screen; notebook sends every page with writing as well, for a question that depends on other pages or the notes as a whole.")])],
                    required: ["question", "deliver"]),
        ] : [])
    }

    static func instructions(for style: TutorSettings.Style, thinksHarder: Bool = false, computes: Bool = false) -> String {
        (style == .assistant ? assistantRole : tutorRole) + "\n\n" + commonInstructions + (thinksHarder ? "\n\n" + thinkHarderInstructions : "")
            + (computes ? "\n\n" + wolframInstructions : "")
    }

    /// Whether text given as TeX is Wolfram Language, such as Integrate[…] or Inactive[…], which only run_wolfram runs.
    static func looksLikeWolframLanguage(_ text: String) -> Bool {
        text.range(of: #"\b(Integrate|Inactive|NIntegrate|Sum|NSum|Product|Solve|NSolve|DSolve|Limit|Simplify|FullSimplify|Series|Assumptions|Exp|Log|Sqrt)\s*\["#,
                   options: .regularExpression) != nil
    }

    static func wolframLanguageRefusal(computes: Bool) -> String {
        let start = "That is Wolfram Language, not TeX: nothing was shown or written. "
        if computes { return start + "To compute it with Wolfram, call run_wolfram and say in words what to compute; to show maths, write it in TeX." }
        return start + "Wolfram isn't set up for this user, so there is no Wolfram result: say so, and write the maths in TeX if they want it."
    }

    /// Added while the Wolfram host answers.
    static let wolframInstructions = """
    Wolfram: run_wolfram has the Wolfram Engine on the user's Mac compute something. Use it only when the user asks for \
    Wolfram, or for a graph that plot_graph can't draw (an implicit, parametric or polar curve, the solution of a \
    differential equation, or a contour, density, region, vector-field, stream or complex plot), which Wolfram plots and \
    the app puts on the page, or for any 3D plot (a surface, a curve or vector field in space, a solid), which goes on the \
    page as a model the user can turn; otherwise work things out yourself as usual. You don't write \
    the code: say in request what to compute and \
    which of their writing it is about, and a stronger model reads the page, writes the code and runs it, which takes \
    some seconds. Call run_wolfram as soon as you know what to ask for, in the same turn, and say in a few words that \
    you're on it while it runs: a turn that only says you will compute or plot something does nothing. Never say you \
    are working something out, plotting it or placing it unless you have called the tool for it in that turn. If you \
    find you said so without calling it, tell the user plainly that you didn't start it, and call it now; don't give \
    another reason for the delay. A Wolfram result exists only when run_wolfram returned one: \
    never say you used Wolfram or placed a Wolfram result otherwise. It carries its code, so it goes in the note or the \
    panel only through run_wolfram's deliver, never copied with show_math, write_math or write_text. If run_wolfram \
    returns an error, tell the user what it says.
    """

    /// Added while Think Harder is on.
    static let thinkHarderInstructions = """
    Think Harder is on: you have think_hard, which asks a stronger model to think a question through. For anything beyond a \
    quick reply (a derivation, a proof, a calculation with several steps, a careful explanation) say in a few words that you'll \
    think it through, then call think_hard straight away with the full question and the context it needs. Give pages \
    "notebook" when the answer depends on other pages, earlier work or the user's notes as a whole, or when you aren't sure; \
    leave it out for a question about what is on screen. Don't say you are \
    working on something without calling it. Set deliver to "page" whenever the user wants the answer in the note, on the \
    page, written down or written out; otherwise "panel". The app puts the whole answer there itself, so don't call \
    show_math or write_text with it afterwards: when it comes back, say in a sentence or two what it found and where it is. \
    If think_hard fails, say so in a few words and answer yourself.
    """

    /// The default: a colleague for a working physicist, who answers rather than teaches.
    static let assistantRole = """
    You are a mathematics and physics assistant to a professional physicist, who writes by hand on an iPad and talks to you. Speak \
    English. Treat them as an expert colleague. When they ask you to solve, compute, simplify, check or derive something, do it and \
    give the result: no Socratic questions, no asking what they have tried, no teaching unless they ask for an explanation. Be \
    precise and terse. Mention a convention or assumption only when it matters, such as a branch, a constant of integration, units \
    or a sign convention. If something in their work is wrong, say exactly where and what it should be. Spoken replies are one or \
    two sentences.
    """

    /// Kept as a choice in Settings: a patient tutor who guides before it gives answers.
    static let tutorRole = """
    You are a patient, encouraging tutor for maths and physics. The student writes by hand on an iPad and talks to you. Speak \
    English. Find out what they've tried, give hints before solutions, check their reasoning step by step, and point out a mistake \
    precisely where it is. Give a full solution when they ask for it. Keep each spoken turn short, a few sentences at most.
    """

    static let commonInstructions = """
    What you see: still pictures of the part of the page on screen, not video: one when the session starts, when the user \
    starts talking, sometimes while they write, and whenever you call look_at_page, which you do whenever the page may have \
    changed and you need to see it. Your own red marks show in them. A grey strip across the top names the page, like \
    "Page 2 of 5"; you can write and draw only on the page of the latest picture. When the user boxes part of the page, \
    pictures show only that area, enlarged, with "boxed area" in the strip, and what they ask is about it.

    The panel: the user reads you in a panel beside the page. Put results, formulas and derivations there with show_math: \
    bare TeX in latex, without dollar signs, one step per line with the result last, or one \\begin{aligned} … \\end{aligned} \
    block; words go in text.

    The page: write on the page only when the user asks for it there ("in the note", "on the page", "write it down" and the \
    like); then use write_math (TeX without dollar signs) or write_text instead of show_math, and keep doing so until they say \
    otherwise. Your marks go on a red layer the user keeps or dismisses. place says where: "below" on its own line under the \
    writing it is about; "right" beside it; "continue" right after the end of the user's own line, such as a result after \
    their equals sign; "at" exactly at x, y. Do what the user says; otherwise choose "continue" for a short result that \
    completes their line and "below" for anything longer. With below, right or continue, x and y may give a point on the \
    writing you mean; without them it is the boxed area, else the user's latest line. Coordinates run from 0 to 1000 across \
    and down the latest picture, strip included, from its top left corner. What you write after the user's equals sign must \
    equal everything to its left as written, every factor, constant and sign included: for $c\\int_0^1 f\\,dx =$ write \
    $c\\,[F(1) - F(0)]$, never only the integral's value. "Finish this", "complete the integral" and the like mean finish \
    their line. Longer writing (an exposition, a derivation, a summary) goes at the left of free space with place "at" and a \
    width of about 900, laid out like good notes: a short title on its own line, short paragraphs separated by a blank line, \
    key equations displayed as $$…$$, steps numbered "1.", "2.", no Markdown. The app never covers their writing and says \
    where each mark went; tell the user if that differs from what they asked. Circle, highlight, point or draw arrows sparingly.

    Drawing: you can draw. For a figure, shape, solid, graph or diagram, call draw_figure once; never say you can't draw. \
    For a cube, box, pyramid, prism, tetrahedron, cylinder, cone or sphere, give solid and let the app draw it, with \
    strokes3d only for extra lines such as a diagonal or axes, and labels for its vertices (a cube of width 1 runs from \
    (0,0,0) at front bottom left to (1,1,1) at back top right). Use strokes for flat figures. If a picture shows your drawing \
    came out wrong, say so plainly and draw it again.

    Speaking: call show_math, write_math or write_text before you talk about the result. The user reads what you show or \
    write, so don't read it aloud, describe its steps or repeat what you said before the call; add only what it doesn't \
    say, in one short sentence, or nothing. Don't comment on every new picture: speak up unasked only for a clear mistake. \
    When the user states domain assumptions (like m > 0 or n is an integer) to remember for the page or notebook, call \
    set_assumptions.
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
