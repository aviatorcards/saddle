import UIKit

/// Clipboard access for fingerprints and for pasting a private key the user already copied.
///
/// Adapted from CoffeeSSH (https://github.com/aviatorcards/CoffeeSSH),
/// Copyright (C) 2026 Tristan, GPL-3.0, `ClipboardHelper`. The terminal-only
/// sensitive-copy path is not used here. A pasted private key is held in memory
/// and then stored in the Keychain; it is not written to a file.
enum ClipboardHelper {
    static func copy(_ string: String) {
        UIPasteboard.general.string = string
    }

    static func paste() -> String? {
        UIPasteboard.general.string
    }
}
