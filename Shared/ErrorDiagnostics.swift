import Foundation

/// A one-line description safe to put in the activity log and in a File Provider error.
///
/// Domain and code stay attached so the next run on a device can tell a local-network
/// denial (POSIX 65) from a missing profile or a keychain failure.
nonisolated enum ErrorDiagnostics {
    static func line(_ error: Error) -> String {
        let ns = error as NSError
        let summary: String
        if let saddle = error as? SaddleError {
            summary = saddle.localizedDescription
        } else {
            summary = SFTPSession.publicDescription(of: error)
        }
        return "\(summary) [\(ns.domain) \(ns.code)]"
    }
}
