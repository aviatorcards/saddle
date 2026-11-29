import Foundation
import Security

/// Locates the App Group shared by the app and the File Provider extension.
///
/// The Mac entitlements name the group `$(TeamIdentifierPrefix)saddle.shared`.
/// iOS requires a `group.` identifier, so the iPhone targets use
/// `group.dev.fddl.saddle.shared`. Both end in `saddle.shared`, which is how a
/// signed process finds its own group without hard-coding the team id.
///
/// The keychain access group is separate. On the Mac it is read from the
/// keychain entitlement and matches the App Group (`TEAMID.saddle.shared`).
/// On iOS, `SecTaskCopyValueForEntitlement` is unavailable, so the access group
/// is chosen in `SecretStore` from the app-group id and the provisioning profile.
nonisolated enum AppGroup {
    /// iOS App Group registered for the iPhone app and its File Provider extension.
    static let iOSApplicationGroup = "group.dev.fddl.saddle.shared"

    /// True for the Mac group (`TEAMID.saddle.shared` or the unsigned fallback)
    /// and for the iOS group, with or without the team prefix the keychain adds.
    static func isSaddleGroup(_ group: String) -> Bool {
        group.hasSuffix("saddle.shared")
    }

    static let identifier: String = {
        #if os(macOS)
        if let task = SecTaskCreateFromSelf(nil),
           let value = SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, nil),
           let groups = value as? [String],
           let group = groups.first(where: isSaddleGroup) {
            return group
        }
        return "saddle.shared"
        #else
        return iOSApplicationGroup
        #endif
    }()

    /// Access group for secrets shared with the extension. Falls back to
    /// `identifier` when this process has no keychain-sharing entitlement, which
    /// is the Mac behavior for an unsigned build.
    ///
    /// On iOS, `SecTaskCopyValueForEntitlement` is unavailable, and the App Group
    /// identifier itself (`group.dev.fddl.saddle.shared`) is already a valid
    /// shared Keychain access group for both the app and its extension.
    static let keychainAccessGroup: String = {
        #if os(macOS)
        if let task = SecTaskCreateFromSelf(nil),
           let value = SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil),
           let groups = value as? [String],
           let group = groups.first(where: isSaddleGroup) {
            return group
        }
        #endif
        return identifier
    }()

    /// Root directory for all shared state. Falls back to the process's own Application
    /// Support folder when the App Group isn't usable (builds signed without a team), in
    /// which case the app and extension can't share state.
    private static let resolvedContainer: (url: URL, isShared: Bool) = {
        let fileManager = FileManager.default
        let fallback = URL.applicationSupportDirectory.appending(path: "Saddle", directoryHint: .isDirectory)
        if let group = fileManager.containerURL(forSecurityApplicationGroupIdentifier: identifier), canWrite(in: group) {
            adoptFallbackState(from: fallback, into: group)
            return (group, true)
        }
        try? fileManager.createDirectory(at: fallback, withIntermediateDirectories: true)
        return (fallback, false)
    }()

    static let containerURL: URL = resolvedContainer.url

    /// False when this process is using its private Application Support folder.
    /// The File Provider extension cannot see profiles, host keys, or the activity log then.
    static let isSharedContainer: Bool = resolvedContainer.isShared

    /// Tries a real write. `isWritableFile` uses access(2), which reports a sandboxed
    /// app's group container as read-only even though writes to it succeed.
    private static func canWrite(in directory: URL) -> Bool {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let probe = directory.appending(path: ".write-probe-\(UUID().uuidString)")
        guard (try? Data().write(to: probe)) != nil else { return false }
        try? FileManager.default.removeItem(at: probe)
        return true
    }

    /// Moves state written to the fallback folder (while the group was unusable) into the
    /// group, so connections saved then are visible to the File Provider extension.
    private static func adoptFallbackState(from fallback: URL, into group: URL) {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: fallback.path), !names.isEmpty else { return }
        for name in names {
            let destination = group.appending(path: name)
            // Never overwrite state that is already shared.
            guard !fileManager.fileExists(atPath: destination.path) else { continue }
            try? fileManager.moveItem(at: fallback.appending(path: name), to: destination)
        }
        if (try? fileManager.contentsOfDirectory(atPath: fallback.path))?.isEmpty == true {
            try? fileManager.removeItem(at: fallback)
        }
    }

    /// Per-connection state directory (item identifier map, directory snapshots, status).
    static func domainDirectory(for profileID: UUID) -> URL {
        let url = containerURL.appending(path: "Domains/\(profileID.uuidString)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

/// Small helpers for reading and writing Codable values as JSON files.
nonisolated enum JSONFile {
    static func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(T.self, from: data)
    }

    static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: url, options: .atomic)
    }
}
