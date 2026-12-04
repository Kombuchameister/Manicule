import Foundation

/// One connection to the Gemini Live API over a WebSocket: JSON messages out, events back on the main actor.
@MainActor
final class GeminiLiveClient {
    struct Call: Sendable {
        let id: String
        let name: String
        let args: [String: JSONValue]
    }

    enum Event {
        case setupComplete
        /// 16-bit little-endian PCM at 24 kHz, mono.
        case audio(Data)
        case studentSaid(String)
        /// Gemini heard the user start (true) or stop (false) speaking.
        case heard(Bool)
        case tutorSaid(String)
        case interrupted
        /// `more` is Gemini saying the turn ended but it means to carry on with another of its own (interactionStatus
        /// IN_PROGRESS), as it does while it thinks harder; IDLE, or no status, is a finished reply.
        case turnComplete(more: Bool)
        case toolCalls([Call])
        case toolCancelled([String])
        case goAway
        case resumable(String)
        case closed(String?)
    }

    static let endpoint = "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"

    var onEvent: ((Event) -> Void)?
    private let apiKey: String
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var reading: Task<Void, Never>?
    private var isClosing = false

    init(apiKey: String) {
        self.apiKey = apiKey
    }

    func connect(setup: JSONValue) {
        guard var parts = URLComponents(string: Self.endpoint) else { return }
        parts.queryItems = [URLQueryItem(name: "key", value: apiKey)]
        guard let url = parts.url else { return }
        let session = URLSession(configuration: .default)
        let task = session.webSocketTask(with: url)
        task.maximumMessageSize = 32 << 20
        self.session = session
        self.task = task
        task.resume()
        send(.object(["setup": setup]))
        reading = Task { [weak self] in await self?.read(task) }
    }

    func close() {
        isClosing = true
        reading?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
        session?.invalidateAndCancel()
        task = nil
        session = nil
    }

    // MARK: Sending

    func sendAudio(_ pcm: Data) {
        send(.object(["realtimeInput": .object(["audio": .object(["data": .string(pcm.base64EncodedString()),
                                                                   "mimeType": .string("audio/pcm;rate=16000")])])]))
    }

    func sendImage(_ jpeg: Data) {
        send(.object(["realtimeInput": .object(["video": .object(["data": .string(jpeg.base64EncodedString()),
                                                                   "mimeType": .string("image/jpeg")])])]))
    }

    func sendText(_ text: String) {
        send(.object(["realtimeInput": .object(["text": .string(text)])]))
    }

    func sendToolResponses(_ responses: [(id: String, name: String, response: JSONValue)]) {
        let list = responses.map { JSONValue.object(["id": .string($0.id), "name": .string($0.name), "response": $0.response]) }
        send(.object(["toolResponse": .object(["functionResponses": .array(list)])]))
    }

    private func send(_ message: JSONValue) {
        guard let task, let data = try? JSONEncoder().encode(message), let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { [weak self] error in
            guard let error else { return }
            Task { @MainActor in self?.finish(error.localizedDescription) }
        }
    }

    // MARK: Receiving

    private func read(_ task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                let data: Data
                switch message {
                case .string(let text): data = Data(text.utf8)
                case .data(let bytes): data = bytes
                @unknown default: continue
                }
                guard let value = try? JSONDecoder().decode(JSONValue.self, from: data), let object = value.objectValue else {
                    TutorLog.write("Unreadable message from the server, \(data.count) bytes: \(String(decoding: data.prefix(200), as: UTF8.self))")
                    continue
                }
                handle(object)
            } catch {
                var reason = task.closeReason.flatMap { String(data: $0, encoding: .utf8) }
                if reason?.isEmpty ?? true { reason = task.closeCode == .invalid ? error.localizedDescription : "Closed (\(task.closeCode.rawValue))" }
                finish(reason)
                return
            }
        }
    }

    private func finish(_ reason: String?) {
        guard task != nil else { return }
        task = nil
        session?.finishTasksAndInvalidate()
        session = nil
        onEvent?(.closed(isClosing ? nil : reason))
    }

    private static let known: Set<String> = ["setupComplete", "serverContent", "toolCall", "toolCallCancellation", "goAway",
                                              "sessionResumptionUpdate", "usageMetadata", "voiceActivity"]
    private static let knownContent: Set<String> = ["modelTurn", "inputTranscription", "outputTranscription", "interrupted",
                                                     "turnComplete", "generationComplete", "turnCompleteReason", "waitingForInput",
                                                     "interactionStatus"]

    private func handle(_ message: [String: JSONValue]) {
        let unknown = Set(message.keys).subtracting(Self.known)
        if !unknown.isEmpty { TutorLog.write("Server sent: \(unknown.sorted().joined(separator: ", ")) \(String(describing: message).prefix(300))") }
        if let content = message["serverContent"]?.objectValue {
            let odd = Set(content.keys).subtracting(Self.knownContent)
            if !odd.isEmpty { TutorLog.write("Server content held: \(odd.sorted().joined(separator: ", ")) \(String(describing: odd.sorted().map { content[$0] }).prefix(300))") }
            if let turn = content["modelTurn"]?.objectValue, !Set(turn.keys).isSubset(of: ["parts", "role"]) {
                TutorLog.write("Model turn held: \(turn.keys.sorted().joined(separator: ", ")).")
            }
            let parts = content["modelTurn"]?.objectValue?["parts"]?.arrayValue ?? []
            for part in parts {
                guard let part = part.objectValue else { continue }
                if let text = part["text"]?.stringValue {
                    TutorLog.write("Model \(part["thought"]?.boolValue == true ? "thought" : "text") part: \(text.prefix(200))")
                }
                // Anything besides voice and text, such as a function call written into the turn, is what Think Harder may be sending.
                let other = Set(part.keys).subtracting(["inlineData", "text", "thought"])
                if !other.isEmpty { TutorLog.write("Model part held: \(other.sorted().joined(separator: ", ")) \(String(describing: part).prefix(400))") }
            }
        }
        if message["setupComplete"] != nil { onEvent?(.setupComplete) }
        if let content = message["serverContent"]?.objectValue {
            if let text = content["inputTranscription"]?.objectValue?["text"]?.stringValue, !text.isEmpty { onEvent?(.studentSaid(text)) }
            if let text = content["outputTranscription"]?.objectValue?["text"]?.stringValue, !text.isEmpty { onEvent?(.tutorSaid(text)) }
            for part in content["modelTurn"]?.objectValue?["parts"]?.arrayValue ?? [] {
                guard let blob = part.objectValue?["inlineData"]?.objectValue, let encoded = blob["data"]?.stringValue,
                      let pcm = Data(base64Encoded: encoded) else { continue }
                onEvent?(.audio(pcm))
            }
            if content["interrupted"]?.boolValue == true { onEvent?(.interrupted) }
            if content["turnComplete"]?.boolValue == true {
                let status = content["interactionStatus"]?.stringValue
                if let status { TutorLog.write("Gemini's status at the end of the turn: \(status).") }
                onEvent?(.turnComplete(more: status == "IN_PROGRESS"))
            }
        }
        if let calls = message["toolCall"]?.objectValue?["functionCalls"]?.arrayValue {
            let parsed = calls.compactMap { call -> Call? in
                guard let object = call.objectValue, let name = object["name"]?.stringValue else { return nil }
                return Call(id: object["id"]?.stringValue ?? "", name: name, args: object["args"]?.objectValue ?? [:])
            }
            if !parsed.isEmpty { onEvent?(.toolCalls(parsed)) }
        }
        if let ids = message["toolCallCancellation"]?.objectValue?["ids"]?.arrayValue {
            onEvent?(.toolCancelled(ids.compactMap(\.stringValue)))
        }
        switch message["voiceActivity"]?.objectValue?["type"]?.stringValue {
        case "ACTIVITY_START": onEvent?(.heard(true))
        case "ACTIVITY_END": onEvent?(.heard(false))
        default: break
        }
        if message["goAway"] != nil { onEvent?(.goAway) }
        if let update = message["sessionResumptionUpdate"]?.objectValue, update["resumable"]?.boolValue == true,
           let handle = update["newHandle"]?.stringValue, !handle.isEmpty {
            onEvent?(.resumable(handle))
        }
    }
}
