import Foundation
import os

/// The first thing the File Provider process records.
///
/// `init(domain:)` used to touch the Keychain before it wrote anything. On iOS that
/// `SecItemCopyMatching` call runs on the file-provider startup thread and can stall
/// the extension there, so Files reports an unknown error and Saddle never sees a log
/// line. This writes an `os_log` line first, then appends to the shared activity log
/// without waiting on the cross-process lock.
nonisolated enum ExtensionLaunchLog {
    /// Filter for this in Console.app (the iPhone selected, this process).
    static let subsystem = "dev.fddl.saddle.fileprovider"

    private static let logger = Logger(subsystem: subsystem, category: "launch")

    static func mark(_ message: String, profileID: UUID? = nil, isError: Bool = false) {
        logger.notice("\(message, privacy: .public)")
        append(message, profileID: profileID ?? Self.unknownProfile, isError: isError)
    }

    static let unknownProfile = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

    /// Same JSON shape as `ActivityLog.Entry`, so the app's Recent Activity list shows it.
    private static func append(_ message: String, profileID: UUID, isError: Bool) {
        struct Line: Encodable {
            var id = UUID()
            var date = Date()
            var profileID: UUID
            var message: String
            var isError: Bool
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard var data = try? encoder.encode(Line(profileID: profileID, message: message, isError: isError)) else { return }
        data.append(0x0A)
        let url = AppGroup.containerURL.appending(path: "activity.jsonl")
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else {
            logger.error("could not open activity log at \(url.path, privacy: .public)")
            return
        }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }
}

/// How long the iPhone app waits for the File Provider extension to report in.
nonisolated enum FileProviderWait {
    static let timeout: TimeInterval = 20

    static func timedOut(since: Date?, now: Date = Date(), stillWaiting: Bool) -> Bool {
        guard stillWaiting, let since else { return false }
        return now.timeIntervalSince(since) >= timeout
    }
}
