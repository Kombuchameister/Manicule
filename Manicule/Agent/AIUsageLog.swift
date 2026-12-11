import Foundation
import Observation

/// Outcome of a single recorded AI or Wolfram Host call.
enum AIUsageOutcome: String, Codable, Sendable, Hashable {
    case succeeded
    case failed
}

/// Metadata for one AI API call, live voice session, or Wolfram Host run.
/// Never stores prompts, replies, or handwritten note contents.
struct AIUsageEntry: Codable, Identifiable, Sendable, Hashable {
    var id: UUID
    var timestamp: Date
    var feature: String
    var provider: String
    var model: String
    var durationSeconds: Double
    var inputTokens: Int?
    var outputTokens: Int?
    var outcome: AIUsageOutcome
    var error: String?

    init(
        id: UUID = UUID(),
        timestamp: Date = .now,
        feature: String,
        provider: String,
        model: String,
        durationSeconds: Double,
        inputTokens: Int? = nil,
        outputTokens: Int? = nil,
        outcome: AIUsageOutcome,
        error: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.feature = feature
        self.provider = provider
        self.model = model
        self.durationSeconds = durationSeconds
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.outcome = outcome
        self.error = error
    }

    var totalTokens: Int? {
        guard inputTokens != nil || outputTokens != nil else { return nil }
        return (inputTokens ?? 0) + (outputTokens ?? 0)
    }
}

/// Persistent, local-only log of API calls made by the app, for the overview in Settings.
@MainActor
@Observable
final class AIUsageLog {
    static let shared = AIUsageLog()
    static let defaultMaxEntries = 2_000

    enum TimeRange: String, CaseIterable, Identifiable, Sendable {
        case last24Hours
        case last7Days
        case last30Days
        case allTime

        var id: String { rawValue }

        var title: String {
            switch self {
            case .last24Hours: String(localized: "24 Hours")
            case .last7Days: String(localized: "7 Days")
            case .last30Days: String(localized: "30 Days")
            case .allTime: String(localized: "All Time")
            }
        }

        func cutoff(from now: Date) -> Date? {
            switch self {
            case .last24Hours: now.addingTimeInterval(-86_400)
            case .last7Days: now.addingTimeInterval(-7 * 86_400)
            case .last30Days: now.addingTimeInterval(-30 * 86_400)
            case .allTime: nil
            }
        }
    }

    struct BucketCount: Equatable, Identifiable, Sendable {
        var name: String
        var count: Int
        var failed: Int
        var inputTokens: Int
        var outputTokens: Int
        var id: String { name }

        var totalTokens: Int { inputTokens + outputTokens }
    }

    struct Summary: Equatable, Sendable {
        var totalCalls: Int
        var succeededCalls: Int
        var failedCalls: Int
        var totalInputTokens: Int
        var totalOutputTokens: Int
        var byProvider: [BucketCount]
        var byFeature: [BucketCount]
        var byModel: [BucketCount]

        var totalTokens: Int { totalInputTokens + totalOutputTokens }
    }

    private(set) var entries: [AIUsageEntry] = []
    private let storageURL: URL?
    private let maxEntries: Int

    init(storageURL: URL? = AIUsageLog.defaultStorageURL(), maxEntries: Int = AIUsageLog.defaultMaxEntries) {
        self.storageURL = storageURL
        self.maxEntries = max(1, maxEntries)
        load()
    }

    static func defaultStorageURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("AIUsageLog.json")
    }

    nonisolated static func log(_ entry: AIUsageEntry) {
        Task { @MainActor in
            AIUsageLog.shared.record(entry)
        }
    }

    func record(_ entry: AIUsageEntry) {
        entries.insert(entry, at: 0)
        if entries.count > maxEntries {
            entries.removeLast(entries.count - maxEntries)
        }
        save()
    }

    func clear() {
        entries = []
        if let storageURL {
            try? FileManager.default.removeItem(at: storageURL)
        }
    }

    func entries(
        in range: TimeRange,
        provider: String? = nil,
        feature: String? = nil,
        now: Date = .now
    ) -> [AIUsageEntry] {
        let cutoff = range.cutoff(from: now)
        return entries.filter { entry in
            if let cutoff, entry.timestamp < cutoff { return false }
            if let provider, entry.provider != provider { return false }
            if let feature, entry.feature != feature { return false }
            return true
        }
    }

    static func summarize(_ entries: [AIUsageEntry]) -> Summary {
        var succeeded = 0
        var failed = 0
        var inputTotal = 0
        var outputTotal = 0

        struct Accumulator {
            var count = 0
            var failed = 0
            var inputTokens = 0
            var outputTokens = 0

            mutating func add(_ entry: AIUsageEntry) {
                count += 1
                if entry.outcome == .failed { failed += 1 }
                inputTokens += entry.inputTokens ?? 0
                outputTokens += entry.outputTokens ?? 0
            }
        }

        var providers: [String: Accumulator] = [:]
        var features: [String: Accumulator] = [:]
        var models: [String: Accumulator] = [:]

        for entry in entries {
            switch entry.outcome {
            case .succeeded: succeeded += 1
            case .failed: failed += 1
            }
            inputTotal += entry.inputTokens ?? 0
            outputTotal += entry.outputTokens ?? 0

            providers[entry.provider, default: Accumulator()].add(entry)
            features[entry.feature, default: Accumulator()].add(entry)
            let modelLabel = entry.model.isEmpty ? entry.provider : "\(entry.provider) · \(entry.model)"
            models[modelLabel, default: Accumulator()].add(entry)
        }

        func sortedBuckets(_ dict: [String: Accumulator]) -> [BucketCount] {
            dict.map { key, acc in
                BucketCount(
                    name: key,
                    count: acc.count,
                    failed: acc.failed,
                    inputTokens: acc.inputTokens,
                    outputTokens: acc.outputTokens
                )
            }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.name < rhs.name
            }
        }

        return Summary(
            totalCalls: entries.count,
            succeededCalls: succeeded,
            failedCalls: failed,
            totalInputTokens: inputTotal,
            totalOutputTokens: outputTotal,
            byProvider: sortedBuckets(providers),
            byFeature: sortedBuckets(features),
            byModel: sortedBuckets(models)
        )
    }

    private func load() {
        guard let storageURL, let data = try? Data(contentsOf: storageURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([AIUsageEntry].self, from: data) {
            entries = Array(decoded.sorted { $0.timestamp > $1.timestamp }.prefix(maxEntries))
        }
    }

    private func save() {
        guard let storageURL else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(entries) else { return }
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: storageURL, options: .atomic)
    }
}
