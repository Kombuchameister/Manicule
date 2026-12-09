import Foundation

/// A plain log of what the tutor's connection and audio did, for finding out why a session misbehaved.
/// Kept in Application Support as TutorDebug.log, cut back when it grows past half a megabyte. It holds no audio or
/// pictures, and in a release build nothing that was said, asked or written either: `quote` gives only its length there.
@MainActor
enum TutorLog {
    static var url: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("TutorDebug.log")
    }

    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    /// What was said, asked or written, for a log line: the text itself, cut to `limit`, in a debug build or the
    /// development app installed beside Manicule; only how long it is in Manicule itself, so the log on someone's
    /// device never holds their conversations or notes.
    nonisolated static func quote(_ text: some StringProtocol, limit: Int) -> String {
        quotesText ? String(text.prefix(limit)) : "(\(text.count) characters)"
    }

    nonisolated static let quotesText: Bool = {
        #if DEBUG
        true
        #else
        Bundle.main.bundleIdentifier?.hasPrefix("com.freyphilipp.dev.") == true
        #endif
    }()

    static func write(_ message: String) {
        guard let url else { return }
        let line = "\(stamp.string(from: .now)) \(message)\n"
        #if DEBUG
        print("[Tutor] \(message)")
        #endif
        let manager = FileManager.default
        try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size = try? manager.attributesOfItem(atPath: url.path)[.size] as? Int, size > 512_000,
           let data = try? Data(contentsOf: url) {
            try? data.suffix(256_000).write(to: url)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }
}
