import AVFoundation

/// The microphone, sent on as 16 kHz PCM in tenth-of-a-second chunks, and the tutor's voice, played as it arrives.
/// Voice processing cancels the tutor's own voice out of the microphone, so it doesn't interrupt itself.
final class TutorAudio: @unchecked Sendable {
    static let sendFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    static let playFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    /// A tenth of a second of 16-bit audio at 16 kHz.
    private static let chunkBytes = 3_200

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var gathered = Data()
    private var queued = 0
    private var muted = false

    /// Called on the main queue with each chunk of the microphone.
    var onChunk: (@MainActor (Data) -> Void)?
    /// Called on the main queue when everything the tutor said has been played.
    var onDrained: (@MainActor () -> Void)?

    var isMuted: Bool {
        get { lock.withLock { muted } }
        set { lock.withLock { muted = newValue; if newValue { gathered.removeAll() } } }
    }

    var isPlaying: Bool { lock.withLock { queued > 0 } }

    func start() throws {
        let input = engine.inputNode
        try? input.setVoiceProcessingEnabled(true)
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: Self.playFormat)
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw TutorError.noMicrophone }
        converter = AVAudioConverter(from: format, to: Self.sendFormat)
        input.installTap(onBus: 0, bufferSize: 2_048, format: format) { [weak self] buffer, _ in self?.take(buffer) }
        engine.prepare()
        try engine.start()
        player.play()
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        player.stop()
        engine.stop()
        lock.withLock {
            queued = 0
            gathered.removeAll()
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
        lock.withLock { queued += 1 }
        player.scheduleBuffer(buffer) { [weak self] in self?.played() }
        if !player.isPlaying { player.play() }
    }

    /// Drops whatever the tutor was still going to say, when the student talks over it.
    func flush() {
        lock.withLock { queued = 0 }
        player.stop()
        player.play()
    }

    private func played() {
        let drained = lock.withLock { () -> Bool in
            guard queued > 0 else { return false }
            queued -= 1
            return queued == 0
        }
        guard drained else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.onDrained?() }
        }
    }

    private func take(_ buffer: AVAudioPCMBuffer) {
        guard let converter, !isMuted else { return }
        let ratio = Self.sendFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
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
            return buffer
        }
        guard error == nil, out.frameLength > 0, let samples = out.int16ChannelData?[0] else { return }
        let bytes = Data(bytes: samples, count: Int(out.frameLength) * 2)
        let chunks = lock.withLock { () -> [Data] in
            gathered.append(bytes)
            var ready: [Data] = []
            while gathered.count >= Self.chunkBytes {
                ready.append(gathered.prefix(Self.chunkBytes))
                gathered.removeFirst(Self.chunkBytes)
            }
            return ready
        }
        guard !chunks.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                for chunk in chunks { self?.onChunk?(chunk) }
            }
        }
    }
}

enum TutorError: LocalizedError {
    case noMicrophone
    case noKey
    case microphoneDenied

    var errorDescription: String? {
        switch self {
        case .noMicrophone: String(localized: "No microphone is available.")
        case .noKey: String(localized: "Add your Gemini API key in Settings → Tutor.")
        case .microphoneDenied: String(localized: "The tutor needs the microphone. Allow it in the Settings app.")
        }
    }
}
