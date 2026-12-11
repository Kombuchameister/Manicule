import UIKit
import Foundation
import Security

/// A Wolfram Engine on another machine, reached over the network (on the user's Mac, over Tailscale), that the
/// assistant sends Wolfram Language to. Set up in Settings › Wolfram: the host's address and the token it printed.
/// The host itself is `WolframHost/` in the repository: it runs each piece of code on its own, in a sandbox, and answers
/// with the result as TeX.
enum WolframHost {
    static let addressKey = "wolfram.address"

    /// The address as set, like `http://100.101.208.102:8765`; nil while none is set.
    static var address: URL? {
        guard let text = UserDefaults.standard.string(forKey: addressKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return URL(string: text.contains("://") ? text : "http://" + text)
    }

    static var isSetUp: Bool { address != nil && WolframToken.read() != nil }

    struct Failure: LocalizedError {
        let message: String
        /// The kernel refused the code itself (it didn't parse, stayed unevaluated, ran too long), so better code may work;
        /// otherwise the host couldn't be reached, started or trusted.
        var fromCode = false
        var errorDescription: String? { message }
    }

    /// What one run gave: the result as TeX and as Wolfram Language, and any messages the kernel printed on the way.
    /// A 2D plot of curves and points comes as `plot` instead, with no TeX; any other 2D plot as `picture`, and a 3D
    /// plot as `model`.
    struct Result: Equatable, Sendable {
        var tex: String
        var text: String
        var messages: [String]
        var seconds: Double
        var plot: Plot?
        var picture: Picture?
        var model: Model? = nil
        var condition: MathAssumption? = nil

        /// Whether it is a plot of any kind, which has no TeX and can't go in the panel.
        var isPlot: Bool { plot != nil || picture != nil || model != nil }
    }

    /// A 3D plot as the host sent it, kept as JSON in the notebook's assets and read as a `WolframMesh`.
    struct Model: Equatable, Sendable {
        var json: Data

        /// Read from the host's answer; nil unless it is a model that can be drawn.
        init?(_ value: JSONValue?) {
            guard let value, WolframMesh(value) != nil, let json = try? JSONEncoder().encode(value) else { return nil }
            self.json = json
        }
    }

    /// A plot Wolfram drew itself, as PDF for light paper and for dark.
    struct Picture: Equatable, Sendable {
        var light: Data
        var dark: Data

        /// Read from the host's answer; nil unless both are PDFs.
        init?(_ value: JSONValue?) {
            guard let light = value?["light"]?.stringValue.flatMap({ Data(base64Encoded: $0) }),
                  let dark = value?["dark"]?.stringValue.flatMap({ Data(base64Encoded: $0) }),
                  FigureArt.page(light) != nil, FigureArt.page(dark) != nil else { return nil }
            self.light = light
            self.dark = dark
        }

        /// Height over width, as Wolfram drew it.
        var aspect: CGFloat { FigureArt.page(light).map(FigureArt.aspect) ?? 0.75 }
    }

    /// The app's colours, sent with each run: a picture's frame and labels take the ink, and its dark version swaps each
    /// curve colour the code used for its dark twin. The thinking model is told to colour curves with `palette`.
    static let palette: [TextBox.Tint] = [.cobalt, .tomato, .moss, .plum]

    static var style: JSONValue {
        func hex(_ tint: TextBox.Tint, dark: Bool) -> JSONValue { .string(SVGText.color(tint.color(onDark: dark)).hex) }
        return .object(["ink": .array([hex(.ink, dark: false), hex(.ink, dark: true)]),
                        "palette": .array(palette.map { .array([hex($0, dark: false), hex($0, dark: true)]) })])
    }

    /// The palette as Wolfram Language colours, for the thinking model's brief.
    static var paletteForCode: String {
        palette.map { "RGBColor[\"\(SVGText.color($0.color(onDark: false)).hex)\"] (\($0.rawValue))" }.joined(separator: ", ")
    }

    /// A plot Wolfram computed and the app draws: each curve's lines and dots in plot coordinates, in the order Wolfram
    /// coloured them, with its ranges and its height over its width.
    struct Plot: Equatable, Sendable {
        struct Curve: Equatable, Sendable {
            var segments: [[CGPoint]]
            var dots: [CGPoint]
        }

        var curves: [Curve]
        var x: ClosedRange<Double>
        var y: ClosedRange<Double>
        var aspect: Double

        /// Read from the host's answer; nil when it holds nothing to draw.
        init?(_ value: JSONValue?) {
            guard let value, let list = value["curves"]?.arrayValue else { return nil }
            func points(_ numbers: JSONValue?) -> [CGPoint] {
                let flat = numbers?.arrayValue?.compactMap(\.doubleValue) ?? []
                return stride(from: 0, to: flat.count - 1, by: 2).compactMap { index in
                    let x = flat[index], y = flat[index + 1]
                    return x.isFinite && y.isFinite ? CGPoint(x: x, y: y) : nil
                }
            }
            func range(_ pair: JSONValue?) -> ClosedRange<Double>? {
                guard let ends = pair?.arrayValue?.compactMap(\.doubleValue), ends.count == 2,
                      ends.allSatisfy(\.isFinite), ends[0] < ends[1] else { return nil }
                return ends[0]...ends[1]
            }
            curves = list.map { curve in
                Curve(segments: (curve["segments"]?.arrayValue ?? []).map(points).filter { $0.count >= 2 }, dots: points(curve["dots"]))
            }.filter { !$0.segments.isEmpty || !$0.dots.isEmpty }
            guard !curves.isEmpty, let x = range(value["x"]), let y = range(value["y"]) else { return nil }
            self.x = x
            self.y = y
            let aspect = value["aspect"]?.doubleValue ?? 0
            self.aspect = aspect.isFinite && aspect > 0 ? aspect : 0.75
        }
    }

    /// Whether the host answers with this token, within a few seconds.
    static func isAvailable() async -> Bool { await problem() == nil }

    /// Why the host can't be used, or nil when it answers with this token.
    static func problem() async -> String? {
        guard let request = request("health", timeout: 4) else {
            return String(localized: "Set the host's address and token in Settings › Wolfram.")
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let answer = try? JSONValue.parse(data)
            if status == 200, answer?["ok"]?.boolValue == true { return nil }
            return answer?["error"]?.stringValue ?? String(localized: "The host answered with status \(status).")
        } catch let error as URLError where error.code == .timedOut {
            // It took the connection but is busy with a long run, which holds up everything else: it is running.
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Runs the code on the host, starting it first if it has stopped. Throws with the host's own explanation when the
    /// code fails there: it doesn't parse, takes too long, or uses something the host doesn't allow.
    static func run(_ code: String, assumptions: [String] = []) async throws -> Result {
        guard var request = request("run", timeout: 45) else {
            throw Failure(message: String(localized: "No Wolfram host is set up in Settings › Wolfram."))
        }
        let started = Date.now
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: JSONValue] = ["code": .string(code), "style": style]
        let cleanAssumptions = assumptions.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !cleanAssumptions.isEmpty {
            body["assumptions"] = .array(cleanAssumptions.map(JSONValue.string))
        }
        request.httpBody = try JSONEncoder().encode(JSONValue.object(body))
        do {
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await URLSession.shared.data(for: request)
            } catch let error as URLError where isNotRunning(error) {
                // It stopped after sitting idle: wake it and send the code again.
                if let problem = await start() { throw Failure(message: problem) }
                (data, response) = try await URLSession.shared.data(for: request)
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let parsed = try parse(data, status: status)
            AIUsageLog.log(AIUsageEntry(
                feature: String(localized: "Wolfram Host"),
                provider: String(localized: "Wolfram Host"),
                model: "",
                durationSeconds: Date.now.timeIntervalSince(started),
                outcome: .succeeded
            ))
            return parsed
        } catch {
            AIUsageLog.log(AIUsageEntry(
                feature: String(localized: "Wolfram Host"),
                provider: String(localized: "Wolfram Host"),
                model: "",
                durationSeconds: Date.now.timeIntervalSince(started),
                outcome: .failed,
                error: error.localizedDescription
            ))
            throw error
        }
    }

    /// The host isn't listening: it stops itself when idle. A run that timed out is still running there, so it isn't this.
    static func isNotRunning(_ error: URLError) -> Bool {
        [.cannotConnectToHost, .networkConnectionLost, .cannotFindHost].contains(error.code)
    }

    /// How long a host that was woken gets to answer: the kernel takes some seconds to start and check its licence.
    static let startLimit: Duration = .seconds(45)

    /// Makes sure the host is running: if it doesn't answer, asks the Mac's wake listener (the host's port minus one) to
    /// start it, and waits for it. Nil once it answers, or why it couldn't be started.
    static func start() async -> String? {
        if await problem() == nil { return nil }
        guard var wake = wakeRequest() else {
            return String(localized: "Set the host's address and token in Settings › Wolfram.")
        }
        wake.httpMethod = "POST"
        do {
            let (data, response) = try await URLSession.shared.data(for: wake)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                return (try? JSONValue.parse(data))?["error"]?.stringValue ?? String(localized: "The Mac refused to start the host (status \(status)).")
            }
        } catch {
            return String(localized: "The Mac didn't answer the wake request. Is the host installed with install.sh? \(error.localizedDescription)")
        }
        let clock = ContinuousClock(), deadline = clock.now + startLimit
        var last: String?
        while clock.now < deadline {
            try? await Task.sleep(for: .seconds(1))
            last = await problem()
            if last == nil { return nil }
        }
        return last ?? String(localized: "The host didn't start in time.")
    }

    /// Asks the host to stop now, freeing its kernel. Nothing happens when it isn't running.
    static func stop() async {
        guard var request = request("stop", timeout: 4) else { return }
        request.httpMethod = "POST"
        _ = try? await URLSession.shared.data(for: request)
    }

    /// The wake listener's address: the host's own, one port lower.
    static func wakeURL(for address: URL) -> URL? {
        guard var parts = URLComponents(url: address, resolvingAgainstBaseURL: false) else { return nil }
        parts.port = (parts.port ?? 8765) - 1
        parts.path = "/wake"
        return parts.url
    }

    private static func wakeRequest() -> URLRequest? {
        guard let address, let url = wakeURL(for: address), let token = WolframToken.read() else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// The host's answer read: a result, or the error it gives.
    static func parse(_ data: Data, status: Int) throws -> Result {
        guard let answer = try? JSONValue.parse(data) else {
            throw Failure(message: String(localized: "The Wolfram host gave an answer that couldn't be read (status \(status))."))
        }
        let messages = answer["messages"]?.arrayValue?.compactMap(\.stringValue) ?? []
        guard status == 200, answer["ok"]?.boolValue == true else {
            let error = answer["error"]?.stringValue ?? String(localized: "The Wolfram host refused (status \(status)).")
            throw Failure(message: ([error] + messages).joined(separator: " "), fromCode: status == 200)
        }
        let plot = Plot(answer["plot"]), picture = Picture(answer["picture"]), model = Model(answer["model"])
        if answer["plot"] != nil, plot == nil {
            throw Failure(message: String(localized: "The Wolfram host sent a plot that couldn't be read."))
        }
        if answer["picture"] != nil, picture == nil {
            throw Failure(message: String(localized: "The Wolfram host sent a picture that couldn't be read."))
        }
        if answer["model"] != nil, model == nil {
            throw Failure(message: String(localized: "The Wolfram host sent a 3D plot that couldn't be read."))
        }
        let condition = answer["condition"].flatMap(MathAssumption.init(json:))
        return Result(tex: answer["tex"]?.stringValue ?? "", text: answer["text"]?.stringValue ?? "", messages: messages,
                      seconds: answer["seconds"]?.doubleValue ?? 0, plot: plot, picture: picture, model: model, condition: condition)
    }

    private static func request(_ path: String, timeout: TimeInterval) -> URLRequest? {
        guard let address, let token = WolframToken.read() else { return nil }
        var request = URLRequest(url: address.appending(path: path), timeoutInterval: timeout)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }
}

/// The token the Wolfram host printed, kept in this device's keychain.
enum WolframToken {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.manicule.wolfram",
         kSecAttrAccount as String: "host-token"]
    }

    static func read() -> String? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
              let token = String(data: data, encoding: .utf8), !token.isEmpty else { return nil }
        return token
    }

    @discardableResult
    static func save(_ token: String) -> Bool {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        SecItemDelete(query as CFDictionary)
        guard !trimmed.isEmpty else { return true }
        var item = query
        item[kSecValueData as String] = Data(trimmed.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}
