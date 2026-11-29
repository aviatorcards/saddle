import Foundation

/// Whether typed text matches the pinned host identifier closely enough to replace a changed key.
///
/// Adapted from CoffeeSSH (https://github.com/aviatorcards/CoffeeSSH),
/// Copyright (C) 2026 Tristan, GPL-3.0, `HostKeyVerificationSheet.matchesHostConfirmation`.
/// Modified for Saddle: a changed host key is not a one-tap override. The identifier is
/// `KnownHosts.key(host:port:)`, which is the same `host` or `[host]:port` form.
nonisolated enum HostKeyConfirmation {
    static func matches(_ input: String, expectedHost: String) -> Bool {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return trimmed.caseInsensitiveCompare(expectedHost) == .orderedSame
    }
}
