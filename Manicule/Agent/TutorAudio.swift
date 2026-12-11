import AVFoundation

/// The microphone, sent on as 16 kHz PCM in tenth-of-a-second chunks, and the tutor's voice, played as it arrives.
/// Voice processing cancels the tutor's own voice out of the microphone, so it doesn't interrupt itself.
///
/// iOS can reconfigure the audio hardware at any moment (turning voice processing on does it too), and an engine that is
/// reconfigured stops without saying so. So the engine is rebuilt whenever that happens, and checked before it plays.
final class TutorAudio: @unchecked Sendable {
    static let sendFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    static let playFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    /// A tenth of a second of 16-bit audio at 16 kHz.
    private static let chunkBytes = 3_200

    struct Stats: Sendable {
        var chunksSent = 0
        var buffersQueued = 0
        var buffersPlayed = 0
        var rebuilds = 0
        var voiceProcessing = false
        var inputFormat = ""
        var lastProblem: String?
    }

    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var monoFormat: AVAudioFormat?
    private var gathered = Data()
    private var queued = 0
    private var muted = false
    private var playEndsAt = Date.distantPast
    private var stats = Stats()
    private var running = false
    private var playerID: ObjectIdentifier?
    private var observers: [NSObjectProtocol] = []
    private var watchdog: Timer?
    /// Echo cancellation stopped the engine on this device, so the rest of the session goes without it.
    private var processingFails = 0
    private var usesProcessing: Bool { processingFails < 2 }

    /// Called on the main queue with each chunk of the microphone.
    var onChunk: (@MainActor (Data) -> Void)?
    /// Called on the main queue with how loud the microphone is, 0 to 1, about ten times a second.
    var onLevel: (@MainActor (Float) -> Void)?
    /// Called on the main queue when everything the tutor said has been played.
    var onDrained: (@MainActor () -> Void)?
    /// Called on the main queue with something worth noting in the debug log.
    var onLog: (@MainActor (String) -> Void)?

    var isMuted: Bool {
        get { lock.withLock { muted } }
        set { lock.withLock { muted = newValue; if newValue { gathered.removeAll() } } }
    }

    var isPlaying: Bool { lock.withLock { queued > 0 } }
    /// How long until what has been handed to the player has been heard.
    var secondsLeft: TimeInterval { lock.withLock { max(playEndsAt.timeIntervalSinceNow, 0) } }
    var currentStats: Stats { lock.withLock { stats } }

    func start() throws {
        running = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] note in
            guard let self, (note.object as? AVAudioEngine) === self.engine else { return }
            self.recover("The audio hardware changed")
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            self.recover("Audio was interrupted")
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            self?.recover("Media services were reset", fresh: true)
        })
        watchdog = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.checkPlayer() }
        do {
            try build(voiceProcessing: true)
        } catch {
            processingFails += 1
            log("The engine didn't start with echo cancellation (\(error.localizedDescription)); trying again.")
            try startFresh()
        }
    }

    func stop() {
        running = false
        watchdog?.invalidate()
        watchdog = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        teardown()
        lock.withLock {
            queued = 0
            gathered.removeAll()
            playEndsAt = .distantPast
        }
    }

    /// Plays 16-bit little-endian PCM at 24 kHz.
    func play(_ pcm: Data) {
        let frames = pcm.count / 2
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: Self.playFormat, frameCapacity: AVAudioFrameCount(frames)),
              let out = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        pcm.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for index in 0..<frames { out[index] = Float(Int16(littleEndian: samples[index])) / 32_768 }
        }
        if !engine.isRunning { recover("The engine had stopped before playing") }
        let duration = Double(frames) / Self.playFormat.sampleRate
        lock.withLock {
            queued += 1
            stats.buffersQueued += 1
            playEndsAt = max(playEndsAt, .now).addingTimeInterval(duration)
        }
        let player = player
        player.scheduleBuffer(buffer) { [weak self, weak player] in self?.played(by: player) }
        if !player.isPlaying { player.play() }
    }

    /// Drops whatever the tutor was still going to say, when the student talks over it.
    func flush() {
        lock.withLock {
            queued = 0
            playEndsAt = .distantPast
        }
        player.stop()
        player.play()
    }

    // MARK: Building the engine

    private func build(voiceProcessing: Bool) throws {
        let input = engine.inputNode
        var processing = false
        if voiceProcessing {
            do {
                try input.setVoiceProcessingEnabled(true)
                processing = true
            } catch {
                log("Echo cancellation is unavailable: \(error.localizedDescription)")
            }
        }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: Self.playFormat)
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw TutorError.noMicrophone }
        // Only the first channel is sent: voice processing can give several, and a converter can't always mix them down.
        let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false)!
        lock.withLock {
            playerID = ObjectIdentifier(player)
            monoFormat = mono
            converter = AVAudioConverter(from: mono, to: Self.sendFormat)
            stats.voiceProcessing = processing
            stats.inputFormat = "\(Int(format.sampleRate)) Hz, \(format.channelCount) ch, \(format.commonFormat == .pcmFormatFloat32 ? "float" : "other")"
        }
        input.installTap(onBus: 0, bufferSize: 2_048, format: format) { [weak self] buffer, _ in self?.take(buffer) }
        engine.prepare()
        try engine.start()
        player.play()
        guard engine.isRunning else { throw TutorError.engineStopped }
        log("Audio started: input \(currentStats.inputFormat), echo cancellation \(processing ? "on" : "off").")
    }

    private func teardown() {
        engine.inputNode.removeTap(onBus: 0)
        player.stop()
        engine.stop()
        if engine.attachedNodes.contains(player) { engine.detach(player) }
    }

    /// Gets a stopped engine going again: the same engine first, which keeps what it was going to play, then a new one.
    /// An engine with echo cancellation that keeps stopping counts against echo cancellation.
    private func recover(_ reason: String, fresh: Bool = false) {
        guard running else { return }
        lock.withLock { stats.rebuilds += 1 }
        if !fresh {
            // A reconfigured engine may have dropped its connections, so the player is connected again before it starts.
            engine.stop()
            engine.connect(player, to: engine.mainMixerNode, format: Self.playFormat)
            do {
                try engine.start()
                player.play()
            } catch {}
        }
        if !fresh, engine.isRunning {
            log("\(reason); the engine is running again.")
            return
        }
        if lock.withLock({ stats.voiceProcessing }) { processingFails += 1 }
        log("\(reason); starting a new engine\(usesProcessing ? "" : " without echo cancellation").")
        do {
            try startFresh()
        } catch {
            lock.withLock { stats.lastProblem = error.localizedDescription }
            log("The engine couldn't start again: \(error.localizedDescription)")
        }
        drainedIfIdle()
    }

    /// Voice that should have been heard a second ago and wasn't means the player is stuck, whatever the engine says.
    private func checkPlayer() {
        let stuck = lock.withLock { queued > 0 && playEndsAt.addingTimeInterval(1) < .now }
        guard running, stuck else { return }
        recover("The player stopped playing", fresh: true)
    }

    /// A new engine, as the old one may be stuck in the configuration it had. What was still to play is dropped.
    private func startFresh() throws {
        teardown()
        engine = AVAudioEngine()
        player = AVAudioPlayerNode()
        lock.withLock {
            queued = 0
            playEndsAt = .distantPast
        }
        do {
            try build(voiceProcessing: usesProcessing)
        } catch where usesProcessing {
            processingFails += 1
            log("Echo cancellation stopped the engine again: \(error.localizedDescription)")
            try startFresh()
        }
    }

    private func played(by node: AVAudioPlayerNode?) {
        // A buffer of an engine that has since been replaced tells nothing about the new one.
        let drained = lock.withLock { () -> Bool in
            stats.buffersPlayed += 1
            guard let node, ObjectIdentifier(node) == playerID, queued > 0 else { return false }
            queued -= 1
            return queued == 0
        }
        guard drained else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.onDrained?() }
        }
    }

    private func drainedIfIdle() {
        guard !isPlaying else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.onDrained?() }
        }
    }

    private func log(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.onLog?(message) }
        }
    }

    /// Logs a problem from the audio thread once, not ten times a second.
    private func report(_ problem: String) {
        let isNew = lock.withLock { () -> Bool in
            defer { stats.lastProblem = problem }
            return stats.lastProblem != problem
        }
        if isNew { log(problem) }
    }

    // MARK: The microphone

    private func take(_ buffer: AVAudioPCMBuffer) {
        let (converter, mono, isMuted) = lock.withLock { (self.converter, monoFormat, muted) }
        guard buffer.floatChannelData != nil else {
            report("The microphone gives samples in a format the tutor can't read.")
            return
        }
        guard let converter, let mono, !isMuted, buffer.frameLength > 0,
              let channel = buffer.floatChannelData?[0],
              let first = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameLength),
              let firstOut = first.floatChannelData?[0] else { return }
        first.frameLength = buffer.frameLength
        let stride = buffer.stride
        var power: Float = 0
        for index in 0..<Int(buffer.frameLength) {
            let sample = channel[index * stride]
            firstOut[index] = sample
            power += sample * sample
        }
        let level = min(sqrt(power / Float(buffer.frameLength)) * 8, 1)

        let ratio = Self.sendFormat.sampleRate / mono.sampleRate
        let capacity = AVAudioFrameCount(Double(first.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: Self.sendFormat, frameCapacity: capacity) else { return }
        var given = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return first
        }
        if let error {
            report("The microphone couldn't be converted: \(error.localizedDescription)")
            return
        }
        guard out.frameLength > 0, let samples = out.int16ChannelData?[0] else { return }
        // Without echo cancellation the microphone would hear the tutor and it would interrupt itself,
        // so while it talks, and a moment after, the microphone sends silence.
        let deaf = lock.withLock { !stats.voiceProcessing && playEndsAt.addingTimeInterval(0.4) > .now }
        let bytes = deaf ? Data(count: Int(out.frameLength) * 2) : Data(bytes: samples, count: Int(out.frameLength) * 2)
        let heard: Float = deaf ? 0 : level
        let chunks = lock.withLock { () -> [Data] in
            gathered.append(bytes)
            var ready: [Data] = []
            while gathered.count >= Self.chunkBytes {
                ready.append(gathered.prefix(Self.chunkBytes))
                gathered.removeFirst(Self.chunkBytes)
            }
            stats.chunksSent += ready.count
            return ready
        }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.onLevel?(heard)
                for chunk in chunks { self?.onChunk?(chunk) }
            }
        }
    }
}

enum TutorError: LocalizedError {
    case noMicrophone
    case noKey
    case noServer
    case microphoneDenied
    case engineStopped

    var errorDescription: String? {
        switch self {
        case .noMicrophone: String(localized: "No microphone is available.")
        case .noKey: TutorSettings.liveProvider == .gemini ? String(localized: "Add your Gemini API key in Settings → AI Providers.")
                                                           : String(localized: "Add the API key for \(TutorSettings.liveProvider.title) in Settings → AI Providers.")
        case .noServer: String(localized: "Set the live voice server's address in Settings → AI Providers and its model in Settings → AI Models.")
        case .microphoneDenied: String(localized: "The tutor needs the microphone. Allow it in the Settings app.")
        case .engineStopped: String(localized: "The audio engine stopped right after starting.")
        }
    }
}
