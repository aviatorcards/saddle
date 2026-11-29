import Foundation
import CryptoKit
import NIOCore
import NIOSSH

/// Trust-on-first-use host key store, shared between the app and the extension.
///
/// The app asks the user to confirm a new host's fingerprint before connecting; the
/// extension only accepts keys that are already trusted, because it can't show UI.
nonisolated enum KnownHosts {
    private static var url: URL { AppGroup.containerURL.appending(path: "known_hosts.json") }

    enum Verdict: Equatable, Sendable {
        case trusted
        case unknown
        case changed(previousFingerprint: String)
        /// The pin file exists but could not be read. Not the same as a first connection.
        case unavailable(String)
    }

    /// Shown when a saved pin list cannot be decoded. Connections stay closed.
    static let unavailableMessage = "Saved host keys could not be read. Saddle will not connect until they can, so a pinned key is not replaced."

    static func key(host: String, port: Int) -> String {
        port == 22 ? host.lowercased() : "[\(host.lowercased())]:\(port)"
    }

    static func verdict(host: String, port: Int, presentedKey: String) -> Verdict {
        switch loadStore() {
        case .unavailable(let reason):
            return .unavailable(reason)
        case .ready(let stored):
            guard let existing = stored[key(host: host, port: port)] else { return .unknown }
            return normalized(existing) == normalized(presentedKey)
                ? .trusted
                : .changed(previousFingerprint: fingerprint(ofOpenSSHKey: existing))
        }
    }

    static func unavailabilityReason() -> String? {
        if case .unavailable(let reason) = loadStore() { return reason }
        return nil
    }

    static func trust(host: String, port: Int, openSSHKey: String) throws {
        try mutateStore { stored in
            stored[key(host: host, port: port)] = normalized(openSSHKey)
        }
    }

    static func forget(host: String, port: Int) {
        try? mutateStore { stored in
            stored[key(host: host, port: port)] = nil
        }
    }

    struct HostEntry: Identifiable, Hashable, Sendable {
        public var id: String { key }
        public let key: String
        public let host: String
        public let port: Int
        public let keyType: String
        public let fingerprint: String
        public let openSSHKey: String

        public init(key: String, host: String, port: Int, keyType: String, fingerprint: String, openSSHKey: String) {
            self.key = key
            self.host = host
            self.port = port
            self.keyType = keyType
            self.fingerprint = fingerprint
            self.openSSHKey = openSSHKey
        }
    }

    static func parseKey(_ key: String) -> (host: String, port: Int) {
        if key.hasPrefix("[") && key.contains("]:") {
            let withoutLeadingBracket = key.dropFirst()
            let parts = withoutLeadingBracket.split(separator: "]:", maxSplits: 1)
            if parts.count == 2, let port = Int(parts[1]) {
                return (String(parts[0]), port)
            }
        }
        return (key, 22)
    }

    static func allEntries() -> [HostEntry] {
        let stored = readStore()
        return stored.map { key, openSSHKey in
            let (host, port) = parseKey(key)
            let keyType = String(openSSHKey.split(separator: " ").first ?? "unknown")
            let fp = fingerprint(ofOpenSSHKey: openSSHKey)
            return HostEntry(
                key: key,
                host: host,
                port: port,
                keyType: keyType,
                fingerprint: fp,
                openSSHKey: openSSHKey
            )
        }.sorted { ($0.host, $0.port) < ($1.host, $1.port) }
    }

    static func forgetAll() {
        try? mutateStore { stored in
            stored.removeAll()
        }
    }

    /// Missing and empty files are an empty pin list. Bytes that are not a JSON object
    /// are a failure: treating them as "no pins" would let a bad read replace a trusted key.
    enum StoreRead: Equatable {
        case ready([String: String])
        case unavailable(String)
    }

    static func interpretStoredData(_ data: Data?) -> StoreRead {
        guard let data, !data.isEmpty else { return .ready([:]) }
        do {
            return .ready(try JSONDecoder().decode([String: String].self, from: data))
        } catch {
            return .unavailable(unavailableMessage)
        }
    }

    /// The app and the extension are different processes. The in-memory mutex is not enough.
    private static func readStore() -> [String: String] {
        if case .ready(let stored) = loadStore() { return stored }
        return [:]
    }

    private static func loadStore() -> StoreRead {
        guard FileManager.default.fileExists(atPath: url.path) else { return .ready([:]) }
        let locked = try? FileLock.withLock(url: url) { try Data(contentsOf: url) }
        if let locked {
            return interpretStoredData(locked)
        }
        if let data = try? Data(contentsOf: url) {
            return interpretStoredData(data)
        }
        return .unavailable(unavailableMessage)
    }

    private static func mutateStore(_ body: (inout [String: String]) -> Void) throws {
        try FileLock.withLock(url: url) {
            let data = FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
            switch interpretStoredData(data) {
            case .unavailable(let reason):
                throw SaddleError.knownHostsUnavailable(reason)
            case .ready(var stored):
                body(&stored)
                try JSONFile.write(stored, to: url)
            }
        }
    }

    /// `"<type> <base64>"` with any trailing comment removed.
    static func normalized(_ openSSHKey: String) -> String {
        openSSHKey.split(separator: " ").prefix(2).joined(separator: " ")
    }

    /// OpenSSH-style `SHA256:` fingerprint, as shown by `ssh-keygen -lf`.
    static func fingerprint(ofOpenSSHKey openSSHKey: String) -> String {
        let parts = openSSHKey.split(separator: " ")
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) else { return "unknown" }
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
        return "SHA256:" + digest.trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }
}

/// Validates the server's host key against `KnownHosts` and remembers what it saw,
/// so callers can surface a precise error when the handshake is rejected.
nonisolated final class KnownHostValidator: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    struct Observation: Sendable {
        let openSSHKey: String
        let verdict: KnownHosts.Verdict
    }

    let host: String
    let port: Int
    /// `Mutex` is iOS 18. NSLock keeps the same handshake-thread vs. caller exclusion on iOS 17.
    private let lock = NSLock()
    private var storedObservation: Observation?

    init(host: String, port: Int) {
        self.host = host
        self.port = port
    }

    var observation: Observation? {
        lock.lock()
        defer { lock.unlock() }
        return storedObservation
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let presented = String(openSSHPublicKey: hostKey)
        let verdict = KnownHosts.verdict(host: host, port: port, presentedKey: presented)
        lock.lock()
        storedObservation = Observation(openSSHKey: presented, verdict: verdict)
        lock.unlock()

        switch verdict {
        case .trusted:
            validationCompletePromise.succeed(())
        case .unknown:
            validationCompletePromise.fail(SaddleError.unknownHostKey(
                host: host, port: port,
                fingerprint: KnownHosts.fingerprint(ofOpenSSHKey: presented),
                openSSHKey: presented))
        case .changed(let previous):
            validationCompletePromise.fail(SaddleError.hostKeyChanged(
                host: host, port: port,
                fingerprint: KnownHosts.fingerprint(ofOpenSSHKey: presented),
                previousFingerprint: previous,
                openSSHKey: presented))
        case .unavailable(let reason):
            validationCompletePromise.fail(SaddleError.knownHostsUnavailable(reason))
        }
    }
}
