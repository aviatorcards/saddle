import FileProvider
import Network
import Observation
import UIKit
import UserNotifications

struct AppNotice: Identifiable, Equatable {
    let id = UUID()
    var title: String
    var message: String
    var openURL: URL?
}

/// Saved connections and File Provider domains for the iPhone app.
///
/// The connect path matches the Mac app: verify the host key in the app, then register
/// a domain. The extension still refuses a key the app has not pinned.
@Observable
final class IOSAppModel {
    var settings = AppSettings()
    private(set) var profiles: [ConnectionProfile] = ProfileStore.load()
    private(set) var mountedIDs: Set<UUID> = []
    private(set) var statuses: [UUID: DomainStatus] = [:]
    private(set) var activity: [ActivityLog.Entry] = []
    private(set) var busyIDs: Set<UUID> = []
    var hostKeyPrompt: HostKeyPrompt?
    var notice: AppNotice?

    private var localErrors: [UUID: String] = [:]
    @ObservationIgnored private var trustContinuation: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var lastRefresh: [UUID: Date] = [:]
    @ObservationIgnored private var waitingSince: [UUID: Date] = [:]
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private var networkWasDown = false

    init() {
        Task { await reloadDomains() }
        startPolling()
        startNetworkMonitor()
    }

    func state(for profile: ConnectionProfile) -> ConnectionState {
        if busyIDs.contains(profile.id) { return .connecting }
        guard mountedIDs.contains(profile.id) else {
            return localErrors[profile.id].map(ConnectionState.error) ?? .disconnected
        }
        if let message = localErrors[profile.id] { return .error(message) }
        // A domain can be registered before the extension has connected. Green means
        // the extension reported a live session, not merely that Files lists the location.
        guard let status = statuses[profile.id] else { return .connecting }
        switch status.state {
        case .error: return .error(status.message ?? "Connection error")
        case .connecting: return .connecting
        case .idle, .connected: return status.transfers.isEmpty ? .connected : .syncing
        }
    }

    var activeTransfers: [(profile: ConnectionProfile, transfer: DomainStatus.Transfer)] {
        profiles.flatMap { profile in
            (statuses[profile.id]?.transfers ?? []).map { (profile, $0) }
        }
    }

    func profile(withID id: UUID) -> ConnectionProfile? {
        profiles.first { $0.id == id }
    }

    func needsHostKeyReview(_ profile: ConnectionProfile) -> Bool {
        guard case .error(let message) = state(for: profile) else { return false }
        let lower = message.lowercased()
        return lower.contains("authenticity") || lower.contains("host key has changed")
    }

    func save(_ profile: ConnectionProfile) {
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[index] = profile
        } else {
            profiles.append(profile)
        }
        persist()
        if mountedIDs.contains(profile.id) {
            Task {
                try? await NSFileProviderManager.add(domain(for: profile))
                try? await NSFileProviderManager(for: domain(for: profile))?.signalEnumerator(for: .workingSet)
                try? await NSFileProviderManager(for: domain(for: profile))?.signalEnumerator(for: .rootContainer)
            }
        }
    }

    func delete(_ profile: ConnectionProfile) async {
        if mountedIDs.contains(profile.id) { await disconnect(profile) }
        SecretStore.removeAll(for: profile.id)
        try? FileManager.default.removeItem(at: AppGroup.domainDirectory(for: profile.id))
        profiles.removeAll { $0.id == profile.id }
        persist()
    }

    func discardUnsaved(_ profile: ConnectionProfile) {
        guard !profiles.contains(where: { $0.id == profile.id }) else { return }
        SecretStore.removeAll(for: profile.id)
    }

    func importProfiles(_ imported: [ConnectionProfile]) -> Int {
        let existing = Set(profiles.map { "\($0.username)@\($0.host):\($0.port)" })
        let new = imported.filter { !existing.contains("\($0.username)@\($0.host):\($0.port)") }
        profiles.append(contentsOf: new)
        persist()
        return new.count
    }

    private func persist() {
        do {
            try ProfileStore.save(profiles)
        } catch {
            showNotice(title: "Couldn't save connections", message: error.localizedDescription)
        }
    }

    func connect(_ profile: ConnectionProfile) async {
        guard !busyIDs.contains(profile.id) else { return }
        busyIDs.insert(profile.id)
        localErrors[profile.id] = nil
        defer { busyIDs.remove(profile.id) }

        do {
            _ = try await verify(profile)
            try await NSFileProviderManager.add(domain(for: profile))
            mountedIDs.insert(profile.id)
            var waiting = DomainStatus()
            waiting.state = .connecting
            waiting.message = "Waiting for Files to connect…"
            waiting.write(for: profile.id)
            statuses[profile.id] = waiting
            waitingSince[profile.id] = Date()
            ActivityLog.append("Added \(profile.displayName) to Files", profileID: profile.id)
            let rawIdentifier = profile.domainIdentifier.rawValue
            let displayName = profile.displayName
            let profileID = profile.id
            Task {
                let report = await Task.detached {
                    await DomainProbe.inspect(
                        identifier: NSFileProviderDomainIdentifier(rawIdentifier),
                        displayName: displayName)
                }.value
                ActivityLog.append(report, profileID: profileID, isError: !report.contains("domain root listed"))
                activity = ActivityLog.recent(limit: 20)
            }
            if settings.notifyOnMount {
                notify(title: "\(profile.displayName) mounted", body: "Connected to \(profile.host)")
            }
            if settings.openInFinderOnMount {
                await openInFiles(profile)
            }
        } catch {
            fail(profile, error)
        }
    }

    func disconnect(_ profile: ConnectionProfile) async {
        do {
            try await NSFileProviderManager.remove(domain(for: profile))
            mountedIDs.remove(profile.id)
            statuses[profile.id] = nil
            waitingSince[profile.id] = nil
            localErrors[profile.id] = nil
            ActivityLog.append("Disconnected \(profile.displayName)", profileID: profile.id)
            if settings.notifyOnDisconnect {
                notify(title: "\(profile.displayName) disconnected", body: "Removed from Files")
            }
        } catch {
            fail(profile, error)
        }
    }

    @discardableResult
    func verify(_ profile: ConnectionProfile) async throws -> String {
        do {
            return try await verifyOnce(profile)
        } catch {
            // The system denies the first local-network connect while the permission
            // alert is on screen, and does not remember that denial. One retry lets
            // Allow land before we give up. The extension cannot show the alert.
            guard SFTPSession.isLocalNetworkDenial(error) else { throw error }
            try? await Task.sleep(for: .seconds(2))
            return try await verifyOnce(profile)
        }
    }

    private func verifyOnce(_ profile: ConnectionProfile) async throws -> String {
        let session = SFTPSession(profile: profile)
        defer { Task { await session.close() } }
        do {
            return try await session.connect()
        } catch SaddleError.unknownHostKey(let host, let port, let fingerprint, let key) {
            guard await confirmTrust(host: host, port: port, fingerprint: fingerprint, previousFingerprint: nil, openSSHKey: key) else {
                throw CancellationError()
            }
            try KnownHosts.trust(host: host, port: port, openSSHKey: key)
            return try await verify(profile)
        } catch SaddleError.hostKeyChanged(let host, let port, let fingerprint, let previous, let key) {
            guard await confirmTrust(host: host, port: port, fingerprint: fingerprint, previousFingerprint: previous, openSSHKey: key) else {
                throw CancellationError()
            }
            try KnownHosts.trust(host: host, port: port, openSSHKey: key)
            return try await verify(profile)
        }
    }

    func hasPendingUploads(_ profile: ConnectionProfile) -> Bool {
        statuses[profile.id]?.transfers.contains { $0.isUpload } == true
    }

    func openInFiles(_ profile: ConnectionProfile) async {
        guard mountedIDs.contains(profile.id), let manager = NSFileProviderManager(for: domain(for: profile)) else {
            showNotice(title: "Not in Files yet", message: "Connect \(profile.displayName) first. It appears under Browse → Locations.")
            return
        }
        if let visible = try? await manager.getUserVisibleURL(for: .rootContainer),
           let filesURL = FilesLocationLink.filesAppURL(forUserVisibleFileURL: visible),
           await open(filesURL) {
            return
        } else {
            ActivityLog.append("Show in Files could not open the folder URL", profileID: profile.id, isError: true)
            activity = ActivityLog.recent(limit: 20)
        }
        if let root = URL(string: "shareddocuments://"), await open(root) {
            showNotice(
                title: "Opened Files",
                message: "\(profile.displayName) is under Browse → Locations. The folder itself could not be opened directly yet.")
            return
        }
        showNotice(
            title: "Couldn't open Files",
            message: "Open the Files app and look under Browse → Locations for \(profile.displayName).")
    }

    func refresh(_ profile: ConnectionProfile) async {
        guard mountedIDs.contains(profile.id) else { return }
        guard let manager = NSFileProviderManager(for: domain(for: profile)) else {
            ActivityLog.append("NSFileProviderManager(for:) returned nil", profileID: profile.id, isError: true)
            activity = ActivityLog.recent(limit: 20)
            return
        }
        lastRefresh[profile.id] = Date()
        do {
            try await manager.signalEnumerator(for: .workingSet)
        } catch {
            ActivityLog.append("signalEnumerator working set failed \(DomainProbe.describe(error))", profileID: profile.id, isError: true)
        }
        do {
            try await manager.signalEnumerator(for: .rootContainer)
        } catch {
            ActivityLog.append("signalEnumerator root failed \(DomainProbe.describe(error))", profileID: profile.id, isError: true)
        }
        activity = ActivityLog.recent(limit: 20)
    }

    func refreshAll() async {
        await reloadDomains()
        for profile in profiles where mountedIDs.contains(profile.id) {
            await refresh(profile)
        }
    }

    func clearActivity() {
        ActivityLog.clear()
        activity = []
    }

    func showNotice(title: String, message: String, openURL: URL? = nil) {
        notice = AppNotice(title: title, message: message, openURL: openURL)
    }

    func openNoticeURL() async {
        guard let url = notice?.openURL else { return }
        _ = await open(url)
    }

    func respondToHostKey(trusted: Bool) {
        hostKeyPrompt = nil
        guard let continuation = trustContinuation else { return }
        trustContinuation = nil
        continuation.resume(returning: trusted)
    }

    private func confirmTrust(host: String, port: Int, fingerprint: String, previousFingerprint: String?, openSSHKey: String) async -> Bool {
        if trustContinuation != nil {
            respondToHostKey(trusted: false)
        }
        return await withCheckedContinuation { continuation in
            hostKeyPrompt = HostKeyPrompt(
                host: host,
                port: port,
                fingerprint: fingerprint,
                previousFingerprint: previousFingerprint,
                openSSHKey: openSSHKey)
            trustContinuation = continuation
        }
    }

    private func domain(for profile: ConnectionProfile) -> NSFileProviderDomain {
        NSFileProviderDomain(identifier: profile.domainIdentifier, displayName: profile.displayName)
    }

    private func reloadDomains() async {
        let domains = (try? await NSFileProviderManager.domains()) ?? []
        mountedIDs = Set(domains.compactMap { UUID(uuidString: $0.identifier.rawValue) })
    }

    private func fail(_ profile: ConnectionProfile, _ error: Error) {
        guard !(error is CancellationError) else { return }
        localErrors[profile.id] = error.localizedDescription
        ActivityLog.append(DomainProbe.describe(error), profileID: profile.id, isError: true)
        if settings.notifyOnConnectionError {
            notify(title: "\(profile.displayName) failed", body: error.localizedDescription)
        }
    }

    private func open(_ url: URL) async -> Bool {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        return await withCheckedContinuation { continuation in
            UIApplication.shared.open(url, options: [:]) { success in
                continuation.resume(returning: success)
            }
        }
    }

    private func startPolling() {
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func tick() async {
        for profile in profiles where mountedIDs.contains(profile.id) {
            let previous = statuses[profile.id]
            let current = DomainStatus.read(for: profile.id)
            statuses[profile.id] = current
            if current?.state == .connected || current?.state == .error {
                waitingSince[profile.id] = nil
            } else if FileProviderWait.timedOut(since: waitingSince[profile.id], stillWaiting: true) {
                waitingSince[profile.id] = nil
                let heartbeat = ExtensionLaunchLog.sharedHeartbeatExists()
                    ? "A heartbeat file is in the shared container."
                    : "No extension heartbeat in the shared container (\(AppGroup.isSharedContainer ? "shared" : "private") \(AppGroup.containerURL.path))."
                let message = "The file provider did not report within 20 seconds. \(heartbeat) On a Mac, open Console.app, select this iPhone, and filter subsystem \(ExtensionLaunchLog.subsystem). Look for \"extension launched\". Also allow Saddle in Settings → Privacy & Security → Local Network."
                localErrors[profile.id] = message
                ActivityLog.append(message, profileID: profile.id, isError: true)
            }
            if current?.state == .error, previous?.state != .error, let message = current?.message, settings.notifyOnConnectionError {
                notify(title: "\(profile.displayName) is unavailable", body: message)
            }
            if Date().timeIntervalSince(lastRefresh[profile.id] ?? .distantPast) >= max(15, profile.refreshInterval) {
                await refresh(profile)
            }
        }
        let recent = ActivityLog.recent(limit: 20)
        if recent != activity { activity = recent }
    }

    private func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let isUp = path.status == .satisfied
            Task { @MainActor in
                guard let self else { return }
                if isUp, self.networkWasDown { await self.refreshAll() }
                self.networkWasDown = !isUp
            }
        }
        pathMonitor.start(queue: .global(qos: .utility))
    }

    private func notify(title: String, body: String) {
        Task {
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }
}
