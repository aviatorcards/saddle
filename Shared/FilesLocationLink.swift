import Foundation

/// Turns a File Provider item URL into a URL the iOS Files app will open.
///
/// `getUserVisibleURL` returns a `file://` URL. Opening that URL does not switch
/// to Files. The Files app's scheme is `shareddocuments://` with the same path.
nonisolated enum FilesLocationLink {
    static func filesAppURL(forUserVisibleFileURL url: URL) -> URL? {
        guard url.isFileURL else { return nil }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = "shareddocuments"
        return components.url
    }
}
