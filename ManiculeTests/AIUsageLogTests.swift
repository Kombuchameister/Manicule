import XCTest
@testable import Manicule

@MainActor
final class AIUsageLogTests: XCTestCase {
    private func tempLogURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-usage-test-\(UUID().uuidString).json")
    }

    func testRecordsPersistsAndClearsEntries() {
        let url = tempLogURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let log = AIUsageLog(storageURL: url, maxEntries: 5)
        XCTAssertTrue(log.entries.isEmpty)

        for i in 1...7 {
            log.record(AIUsageEntry(
                timestamp: Date(timeIntervalSince1970: Double(1_000 + i)),
                feature: "Ask Your Notes",
                provider: "Gemini",
                model: "gemini-2.5-flash",
                durationSeconds: 1.2,
                inputTokens: 100,
                outputTokens: 50,
                outcome: .succeeded
            ))
        }

        XCTAssertEqual(log.entries.count, 5, "enforces maxEntries cap keeping most recent")
        XCTAssertEqual(log.entries.first?.timestamp, Date(timeIntervalSince1970: 1_007))

        // Reload from disk to confirm persistence.
        let reloaded = AIUsageLog(storageURL: url, maxEntries: 5)
        XCTAssertEqual(reloaded.entries.count, 5)
        XCTAssertEqual(reloaded.entries.first?.model, "gemini-2.5-flash")

        reloaded.clear()
        XCTAssertTrue(reloaded.entries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testTimeRangeFilteringAndSummaryAggregation() {
        let url = tempLogURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let now = Date(timeIntervalSinceReferenceDate: 100_000_000)
        let log = AIUsageLog(storageURL: url)

        log.record(AIUsageEntry(
            timestamp: now.addingTimeInterval(-3600), // 1h ago
            feature: "Ask Your Notes",
            provider: "Gemini",
            model: "gemini-2.5-flash",
            durationSeconds: 0.9,
            inputTokens: 200,
            outputTokens: 80,
            outcome: .succeeded
        ))
        log.record(AIUsageEntry(
            timestamp: now.addingTimeInterval(-3 * 86_400), // 3d ago
            feature: "Wolfram Tasks",
            provider: "OpenAI API",
            model: "gpt-5",
            durationSeconds: 2.1,
            inputTokens: 400,
            outputTokens: 120,
            outcome: .failed,
            error: "Rate limited"
        ))
        log.record(AIUsageEntry(
            timestamp: now.addingTimeInterval(-14 * 86_400), // 14d ago
            feature: "Read Maths",
            provider: "Gemini",
            model: "gemini-flash-latest",
            durationSeconds: 1.1,
            inputTokens: 150,
            outputTokens: 40,
            outcome: .succeeded
        ))

        let last24h = log.entries(in: .last24Hours, now: now)
        XCTAssertEqual(last24h.count, 1)

        let last7d = log.entries(in: .last7Days, now: now)
        XCTAssertEqual(last7d.count, 2)

        let last30d = log.entries(in: .last30Days, now: now)
        XCTAssertEqual(last30d.count, 3)

        let geminiOnly = log.entries(in: .allTime, provider: "Gemini", now: now)
        XCTAssertEqual(geminiOnly.count, 2)

        let summary = AIUsageLog.summarize(last30d)
        XCTAssertEqual(summary.totalCalls, 3)
        XCTAssertEqual(summary.succeededCalls, 2)
        XCTAssertEqual(summary.failedCalls, 1)
        XCTAssertEqual(summary.totalInputTokens, 750)
        XCTAssertEqual(summary.totalOutputTokens, 240)
        XCTAssertEqual(summary.totalTokens, 990)
        XCTAssertEqual(summary.byProvider.first?.name, "Gemini")
        XCTAssertEqual(summary.byProvider.first?.count, 2)
        XCTAssertEqual(summary.byProvider.last?.name, "OpenAI API")
        XCTAssertEqual(summary.byProvider.last?.failed, 1)
    }
}
