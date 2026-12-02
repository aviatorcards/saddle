import FileProvider
import Foundation

/// What `fileproviderd` says when the app opens a domain it just registered.
nonisolated enum DomainProbe {
    static func describe(_ error: Error) -> String {
        var parts: [String] = []
        var current: NSError? = error as NSError
        var depth = 0
        while let ns = current, depth < 8 {
            parts.append("\(ns.domain) \(ns.code): \(ns.localizedDescription)")
            current = ns.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return parts.joined(separator: " | ")
    }

    static func inspect(identifier: NSFileProviderDomainIdentifier, displayName: String) async -> String {
        let domain = NSFileProviderDomain(identifier: identifier, displayName: displayName)
        guard let manager = NSFileProviderManager(for: domain) else {
            return "NSFileProviderManager(for:) returned nil for \(identifier.rawValue) (\(displayName))"
        }
        let url: URL
        do {
            url = try await manager.getUserVisibleURL(for: .rootContainer)
        } catch {
            return "getUserVisibleURL failed \(describe(error))"
        }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }

        var coordinateError: NSError?
        var readSummary: String?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinateError) { readURL in
            do {
                let names = try FileManager.default.contentsOfDirectory(atPath: readURL.path)
                readSummary = "domain root listed \(names.count) names"
            } catch {
                readSummary = "domain root read failed \(describe(error))"
            }
        }
        var parts = ["userVisibleURL \(url.path)"]
        if let readSummary { parts.append(readSummary) }
        if let coordinateError {
            parts.append("coordinate failed \(describe(coordinateError))")
        }
        return parts.joined(separator: " | ")
    }
}
