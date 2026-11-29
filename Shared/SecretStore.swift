import Foundation
import Security

/// Stores per-connection secrets in the data protection Keychain, shared with the
/// File Provider extension through the App Group access group.
nonisolated enum SecretStore {
    enum Kind: String, Sendable {
        case password
        case privateKey
        case passphrase
    }

    enum KeychainError: LocalizedError {
        case unexpectedStatus(OSStatus)

        var errorDescription: String? {
            switch self {
            case .unexpectedStatus(let status):
                let message = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
                return "Keychain error: \(message)"
            }
        }
    }

    private static let service = "Saddle"

    /// The shared data protection keychain needs a team-signed build. Without one, fall
    /// back to the process's own login keychain items (not visible to the extension).
    /// False when this process isn't allowed to use the shared data-protection keychain.
    /// Secrets then stay in the login keychain, which the file provider extension cannot read.
    #if os(iOS)
    private static func isAccessGroupEntitled(_ group: String) -> Bool {
        let probe: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "entitlement-probe",
            kSecAttrAccessGroup as String: group,
        ]
        return SecItemCopyMatching(probe as CFDictionary, nil) != errSecMissingEntitlement
    }

    /// The access group both the app and the extension will use, or nil when none of
    /// the candidate names is entitled. App Groups are not the default keychain group,
    /// so every read and write sets this explicitly.
    private static let resolution: (group: String?, tried: [String]) = {
        let candidates = SharedKeychain.candidates(
            appGroup: AppGroup.iOSApplicationGroup,
            provisionedKeychainGroups: SharedKeychain.keychainAccessGroups(in: .main))
        return (SharedKeychain.firstEntitled(candidates, isEntitled: isAccessGroupEntitled), candidates)
    }()

    static let sharedAccessGroup: String? = resolution.group

    static let sharesWithExtension: Bool = resolution.group != nil

    static var diagnosticSummary: String {
        if let group = resolution.group {
            return "shared \(group)"
        }
        let tried = resolution.tried.joined(separator: ", ")
        return "not shared (tried \(tried.isEmpty ? "none" : tried))"
    }
    #else
    static let sharesWithExtension: Bool = {
        var probe: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "entitlement-probe",
            kSecAttrAccessGroup as String: AppGroup.keychainAccessGroup,
        ]
        probe[kSecUseDataProtectionKeychain as String] = true
        return SecItemCopyMatching(probe as CFDictionary, nil) != errSecMissingEntitlement
    }()

    static var diagnosticSummary: String {
        sharesWithExtension ? "shared \(AppGroup.keychainAccessGroup)" : "not shared"
    }
    #endif

    private static var enforcedAccessGroup: String? {
        #if os(iOS)
        sharedAccessGroup
        #else
        sharesWithExtension ? AppGroup.keychainAccessGroup : nil
        #endif
    }

    private static func baseQuery(profileID: UUID, kind: Kind, accessGroup: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "\(profileID.uuidString).\(kind.rawValue)",
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
            #if os(macOS)
            query[kSecUseDataProtectionKeychain as String] = true
            #endif
        }
        return query
    }

    private static func baseQuery(profileID: UUID, kind: Kind) -> [String: Any] {
        baseQuery(profileID: profileID, kind: kind, accessGroup: enforcedAccessGroup)
    }

    static func set(_ value: Data?, for profileID: UUID, kind: Kind) throws {
        let query = baseQuery(profileID: profileID, kind: kind)
        guard let value, !value.isEmpty else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw KeychainError.unexpectedStatus(status)
            }
            return
        }

        let attributes: [String: Any] = [
            kSecValueData as String: value,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
    }

    static func setString(_ value: String?, for profileID: UUID, kind: Kind) throws {
        try set(value.flatMap { $0.isEmpty ? nil : Data($0.utf8) }, for: profileID, kind: kind)
    }

    static func data(for profileID: UUID, kind: Kind) -> Data? {
        if let group = enforcedAccessGroup {
            if let data = itemData(profileID: profileID, kind: kind, accessGroup: group) {
                return data
            }
            #if os(iOS)
            // A build that could not see the shared group stored the secret in this
            // process's default group. Copy it across so the extension can read it.
            if let legacy = itemData(profileID: profileID, kind: kind, accessGroup: nil) {
                try? write(legacy, profileID: profileID, kind: kind, accessGroup: group)
                return legacy
            }
            #endif
            return nil
        }
        return itemData(profileID: profileID, kind: kind, accessGroup: nil)
    }

    private static func itemData(profileID: UUID, kind: Kind, accessGroup: String?) -> Data? {
        var query = baseQuery(profileID: profileID, kind: kind, accessGroup: accessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    #if os(iOS)
    private static func write(_ value: Data, profileID: UUID, kind: Kind, accessGroup: String) throws {
        let query = baseQuery(profileID: profileID, kind: kind, accessGroup: accessGroup)
        let attributes: [String: Any] = [
            kSecValueData as String: value,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
    }
    #endif

    static func string(for profileID: UUID, kind: Kind) -> String? {
        data(for: profileID, kind: kind).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func removeAll(for profileID: UUID) {
        for kind in [Kind.password, .privateKey, .passphrase] {
            try? set(nil, for: profileID, kind: kind)
        }
    }
}
