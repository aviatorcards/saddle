import Foundation

/// Which Keychain access group the iPhone app and its File Provider extension both use.
///
/// A registered app group (`group.…`) is itself a keychain access group, and that
/// string has no team id. The Keychain Sharing entitlement is the team-prefixed
/// form (`TEAMID.group.…`). Both processes try the names in this order and keep
/// the first one the system accepts, so a password written by the app is the one
/// the extension reads.
nonisolated enum SharedKeychain {
    static func candidates(appGroup: String, provisionedKeychainGroups: [String]) -> [String] {
        var ordered: [String] = []
        func append(_ value: String) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !ordered.contains(trimmed) else { return }
            ordered.append(trimmed)
        }
        append(appGroup)
        for group in provisionedKeychainGroups where group == appGroup || group.hasSuffix("." + appGroup) {
            append(group)
        }
        return ordered
    }

    static func firstEntitled(_ candidates: [String], isEntitled: (String) -> Bool) -> String? {
        candidates.first(where: isEntitled)
    }

    /// `embedded.mobileprovision` is a CMS blob with a plist in the middle.
    static func embeddedPlist(inMobileProvision data: Data) -> Data? {
        let startMarker = Data("<?xml".utf8)
        let endMarker = Data("</plist>".utf8)
        guard let start = data.range(of: startMarker),
              let end = data.range(of: endMarker, in: start.lowerBound..<data.endIndex) else { return nil }
        return data[start.lowerBound..<end.upperBound]
    }

    static func keychainAccessGroups(inMobileProvision data: Data) -> [String] {
        guard let plist = embeddedPlist(inMobileProvision: data),
              let root = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              let entitlements = root["Entitlements"] as? [String: Any],
              let groups = entitlements["keychain-access-groups"] as? [String] else { return [] }
        return groups
    }

    static func keychainAccessGroups(in bundle: Bundle) -> [String] {
        guard let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else { return [] }
        return keychainAccessGroups(inMobileProvision: data)
    }
}
