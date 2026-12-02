import FileProvider
import UniformTypeIdentifiers
import Citadel
import os

/// Replicated File Provider for one SFTP connection (one domain per saved profile).
final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, NSFileProviderCustomAction {
    struct RemoteChanges {
        var updated: [FileProviderItem]
        var deleted: [NSFileProviderItemIdentifier]
        var anchor: NSFileProviderSyncAnchor
        /// Identifiers included in `deleted` because an earlier delete removed them.
        /// Acknowledged only after the working set observer has been told.
        var reportedDeletionIDs: [String]
    }

    private let domain: NSFileProviderDomain
    /// Profile captured at init. Operations re-read the saved profile so edits apply
    /// without waiting for the extension process to be relaunched.
    private let profile: ConnectionProfile?
    private let session: SFTPSession?
    private let state: DomainState?
    private let status: StatusReporter?
    private let claims = NameClaims()
    private let pinLock = NSLock()
    private var pinCache: (id: UUID, at: Date, pins: DownloadPins)?

    static let keepDownloadedAction = "dev.fddl.saddle.keepDownloaded"
    static let removeDownloadAction = "dev.fddl.saddle.removeDownload"

    static let log = Logger(subsystem: ExtensionLaunchLog.subsystem, category: "extension")

    required init(domain: NSFileProviderDomain) {
        let profileID = UUID(uuidString: domain.identifier.rawValue)
        ExtensionLaunchLog.mark("extension launched", profileID: profileID)
        self.domain = domain
        let profile = ProfileStore.profile(for: domain.identifier)
        ExtensionLaunchLog.mark(
            profile == nil ? "profile missing" : "profile found",
            profileID: profileID ?? profile?.id,
            isError: profile == nil)
        self.profile = profile
        session = profile.map(SFTPSession.init(profile:))
        state = profile.map { DomainState(profileID: $0.id) }
        status = profile.map { StatusReporter(profileID: $0.id) }
        super.init()
        let notedID = profileID
        DispatchQueue.global(qos: .utility).async {
            let summary = SecretStore.diagnosticSummary
            ExtensionLaunchLog.mark(
                "keychain \(summary)",
                profileID: notedID,
                isError: !SecretStore.sharesWithExtension)
        }
    }

    func invalidate() {
        let session = session, state = state, status = status
        Task {
            await session?.close()
            await state?.flush()
            await status?.set(.idle)
        }
    }

    func currentAnchor() async -> NSFileProviderSyncAnchor {
        guard let state else { return NSFileProviderSyncAnchor(Data()) }
        return NSFileProviderSyncAnchor(await state.syncAnchorData())
    }

    func acknowledgeDeletions(_ identifiers: [String]) async {
        await state?.acknowledgeDeletions(identifiers)
    }

    // MARK: - Bridging

    /// Runs async work for a completion-handler based File Provider call and wires up cancellation.
    private func run<T>(_ progress: Progress, writing: Bool = false, _ work: @escaping () async throws -> T,
                        completion: @escaping (Result<T, Error>) -> Void) -> Progress {
        let task = Task {
            do {
                completion(.success(try await work()))
            } catch {
                completion(.failure(Self.fileProviderError(error, writing: writing)))
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    private struct Context {
        let session: SFTPSession
        let state: DomainState
        let status: StatusReporter
        let profile: ConnectionProfile
        let root: String
    }

    private struct AppliedItem {
        var item: FileProviderItem
        var fetchContent: Bool
    }

    /// Connects if necessary and returns everything an operation needs.
    private func context() async throws -> Context {
        guard let session, let state, let status else { throw SaddleError.profileNotFound }
        let profile = ProfileStore.profile(for: domain.identifier) ?? self.profile
        guard let profile else { throw SaddleError.profileNotFound }
        await session.adopt(profile)
        ExtensionLaunchLog.mark("context connect starting", profileID: profile.id)
        do {
            let root = try await session.connect()
            ExtensionLaunchLog.mark("context connect finished", profileID: profile.id)
            await status.set(.connected)
            return Context(session: session, state: state, status: status, profile: profile, root: root)
        } catch {
            #if os(iOS)
            if SFTPSession.isLocalNetworkDenial(error) {
                try? await Task.sleep(for: .seconds(1))
                if let root = try? await session.connect() {
                    await status.set(.connected)
                    return Context(session: session, state: state, status: status, profile: profile, root: root)
                }
            }
            #endif
            let line = ErrorDiagnostics.line(error)
            ExtensionLaunchLog.mark("context connect failed \(line)", profileID: profile.id, isError: true)
            Self.log.error("connect failed: \(line, privacy: .public)")
            await status.set(.error, message: line)
            throw error
        }
    }

    // MARK: - Paths

    private static func joined(_ parent: String, _ name: String) -> String {
        parent.isEmpty ? name : parent + "/" + name
    }

    private static func childPath(_ parent: String, _ name: String) throws -> String {
        guard RemotePath.isSafeComponent(name) else {
            throw NSFileProviderError(.cannotSynchronize, userInfo: [
                NSLocalizedDescriptionKey: "“\(name)” can't be used as a file name.",
            ])
        }
        return joined(parent, name)
    }

    private static func parent(of relativePath: String) -> String {
        guard let slash = relativePath.lastIndex(of: "/") else { return "" }
        return String(relativePath[..<slash])
    }

    private func absolute(_ relativePath: String, in context: Context) throws -> String {
        guard let resolved = RemotePath.resolved(relativePath, under: context.root) else {
            throw NSFileProviderError(.noSuchItem, userInfo: [
                NSLocalizedDescriptionKey: "That path is outside the mounted folder.",
            ])
        }
        return resolved
    }

    private func relativePath(for identifier: NSFileProviderItemIdentifier, in context: Context) async throws -> String {
        guard let path = await context.state.relativePath(for: identifier) else {
            throw NSFileProviderError(.noSuchItem)
        }
        return path
    }

    private func makeItem(_ entry: RemoteEntry, relativePath: String, in context: Context) async -> FileProviderItem {
        let kept = currentPins(profile: context.profile).keeps(relativePath, keepAll: context.profile.keepAllDownloaded)
        let identifier = await context.state.identifier(for: relativePath)
        if relativePath.isEmpty {
            return FileProviderItem(entry: entry, identifier: .rootContainer, parent: .rootContainer,
                                    filename: context.profile.displayName, keptDownloaded: kept)
        }
        let parent = await context.state.identifier(for: Self.parent(of: relativePath))
        return FileProviderItem(entry: entry, identifier: identifier, parent: parent, keptDownloaded: kept)
    }

    private func recordedVersion(_ entry: RemoteEntry, path: String, profile: ConnectionProfile) -> String {
        let kept = currentPins(profile: profile).keeps(path, keepAll: profile.keepAllDownloaded)
        return "\(entry.metadataVersion)|\(kept ? "kept" : "lazy")"
    }

    private func currentPins(profile: ConnectionProfile) -> DownloadPins {
        pinLock.lock()
        defer { pinLock.unlock() }
        if let pinCache, pinCache.id == profile.id, Date().timeIntervalSince(pinCache.at) < 2 {
            return pinCache.pins
        }
        let pins = DownloadPins.load(from: DownloadPins.fileURL(profileID: profile.id))
        pinCache = (profile.id, Date(), pins)
        return pins
    }

    private func forgetCachedPins() {
        pinLock.lock()
        pinCache = nil
        pinLock.unlock()
    }

    private func shows(_ name: String, profile: ConnectionProfile) -> Bool {
        if RemotePath.isPartialUpload(name) { return false }
        if !profile.showHiddenFiles, name.hasPrefix(".") { return false }
        return true
    }

    /// Picks `name 2.ext`, `name 3.ext`, … so a remote file is never silently overwritten.
    /// The returned path is reserved until `releaseClaim` so two creates can't choose it at once.
    private func claimUniquePath(in parent: String, preferredName name: String, context: Context) async throws -> String {
        var names = [name]
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        for index in 2...999 {
            names.append(ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)")
        }
        for candidate in names {
            let path = try Self.childPath(parent, candidate)
            guard await claims.claim(path) else { continue }
            do {
                if try await !context.session.exists(try absolute(path, in: context)) {
                    return path
                }
            } catch {
                await claims.release(path)
                throw error
            }
            await claims.release(path)
        }
        throw NSFileProviderError(.filenameCollision)
    }

    private func releaseClaim(_ path: String?) async {
        guard let path else { return }
        await claims.release(path)
    }

    // MARK: - Enumeration support

    struct ItemPage {
        var items: [FileProviderItem]
        var nextOffset: Int?
    }

    /// One page of visible items. The snapshot is written when enumeration finishes,
    /// so a partial page is not treated as a deletion of the names Finder has not seen yet.
    func listPage(in container: NSFileProviderItemIdentifier, offset: Int, limit: Int) async throws -> ItemPage {
        let context = try await context()
        guard container != .trashContainer else { throw NSFileProviderError(.noSuchItem) }
        let directory = try await relativePath(for: container, in: context)
        let page = try await context.session.listPage(try absolute(directory, in: context), offset: offset, limit: limit)
        var items: [FileProviderItem] = []
        for entry in page.entries {
            guard shows(entry.name, profile: context.profile) else { continue }
            items.append(await makeItem(entry, relativePath: Self.joined(directory, entry.name), in: context))
        }
        return ItemPage(items: items, nextOffset: page.nextOffset)
    }

    /// Records the full directory and starts prefetching small files. Called after the last page.
    func finishListing(in container: NSFileProviderItemIdentifier) async {
        do {
            let context = try await context()
            let directory = try await relativePath(for: container, in: context)
            let absolutePath = try absolute(directory, in: context)
            let entries = try await context.session.list(absolutePath)
            var snapshot: [String: String] = [:]
            var links = Set<String>()
            for entry in entries {
                let relative = Self.joined(directory, entry.name)
                if entry.isSymlink { links.insert(relative) }
                guard shows(entry.name, profile: context.profile) else { continue }
                let item = await makeItem(entry, relativePath: relative, in: context)
                snapshot[item.itemIdentifier.rawValue] = recordedVersion(entry, path: relative, profile: context.profile)
            }
            await context.state.setSymlinks(links, in: directory)
            await context.state.setSnapshot(snapshot, of: container)
            await context.state.flush()
            await prefetch(directory: directory, absolutePath: absolutePath, context: context)
        } catch {
            Self.log.error("finish listing \(container.rawValue, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Asks the system to materialize the small files in a folder that was just opened.
    /// Two at a time, so a copy or a listing can still get a channel.
    private func prefetch(directory: String, absolutePath: String, context: Context) async {
        let tuning = FinderTuning.load()
        let selected = PrefetchPlanner.select(
            await context.session.prefetchSources(at: absolutePath),
            limits: PrefetchPlanner.Limits(
                enabled: tuning.prefetchEnabled,
                maxFileBytes: UInt64(clamping: max(0, tuning.maxFileBytes)),
                maxFolderBytes: UInt64(clamping: max(0, tuning.maxFolderBytes))))
        guard !selected.isEmpty, let manager = NSFileProviderManager(for: domain) else { return }
        let pins = currentPins(profile: context.profile)
        var identifiers: [NSFileProviderItemIdentifier] = []
        for file in selected {
            let relative = Self.joined(directory, file.name)
            if pins.keeps(relative, keepAll: context.profile.keepAllDownloaded) { continue }
            identifiers.append(await context.state.identifier(for: relative))
        }
        var index = 0
        while index < identifiers.count {
            if Task.isCancelled { return }
            let end = min(index + 2, identifiers.count)
            await withTaskGroup(of: Void.self) { group in
                for identifier in identifiers[index..<end] {
                    group.addTask {
                        try? await manager.requestDownloadForItem(withIdentifier: identifier)
                    }
                }
            }
            index = end
        }
    }

    /// Re-lists enumerated directories and reports what changed remotely.
    ///
    /// `scope` nil is the working set: every directory Finder or Files has opened.
    /// A directory identifier re-lists only that directory. Deletions found for one
    /// folder stay pending until the working set reports them, so a folder refresh
    /// does not swallow a delete the rest of the system still has to hear about.
    func pollRemoteChanges(scope: NSFileProviderItemIdentifier? = nil) async throws -> RemoteChanges {
        let context = try await context()
        let scopeID = scope?.rawValue
        var updated: [FileProviderItem] = []
        var deleted: [NSFileProviderItemIdentifier] = []
        var seenDeletes = Set<String>()

        func recordDelete(_ identifier: NSFileProviderItemIdentifier) {
            let raw = identifier.rawValue
            guard seenDeletes.insert(raw).inserted else { return }
            deleted.append(identifier)
        }

        var reportedDeletionIDs: [String] = []
        if scopeID == nil {
            let pending = await context.state.pendingDeletionIDs()
            reportedDeletionIDs = pending
            for raw in pending {
                recordDelete(NSFileProviderItemIdentifier(raw))
            }
        }

        struct DirectoryJob {
            var directoryID: NSFileProviderItemIdentifier
            var directory: String
            var remoteDirectory: String
            var previous: [String: String]
        }
        var jobs: [DirectoryJob] = []
        for directoryID in await context.state.snapshotDirectories {
            guard RemoteChangeScope.includes(directoryIdentifier: directoryID.rawValue, scope: scopeID) else { continue }
            try Task.checkCancellation()
            guard let directory = await context.state.relativePath(for: directoryID),
                  let previous = await context.state.snapshot(of: directoryID) else {
                await context.state.dropSnapshot(of: directoryID)
                continue
            }
            do {
                let remoteDirectory = try absolute(directory, in: context)
                jobs.append(DirectoryJob(directoryID: directoryID, directory: directory, remoteDirectory: remoteDirectory, previous: previous))
            } catch {
                await context.state.dropSnapshot(of: directoryID)
            }
        }

        // Directories are listed together so the channel pool stays busy. Diffs are applied
        // one directory at a time because they update the shared identifier map.
        let listings = await context.session.listMany(jobs.map(\.remoteDirectory))
        for (job, listing) in zip(jobs, listings) {
            let entries: [RemoteEntry]
            switch listing {
            case .failure(let error):
                if SFTPSession.isMissing(error) {
                    if job.directoryID != .rootContainer {
                        let removed = await context.state.remove(job.directory)
                        await context.state.noteDeletions(removed)
                        if scopeID == nil { reportedDeletionIDs.append(contentsOf: removed) }
                        for raw in removed { recordDelete(NSFileProviderItemIdentifier(raw)) }
                    }
                    continue
                }
                throw error
            case .success(let value):
                entries = value
            }

            var current: [String: String] = [:]
            var links = Set<String>()
            let visibleNames = Set(entries.map(\.name))
            for entry in entries {
                let relative = Self.joined(job.directory, entry.name)
                if entry.isSymlink { links.insert(relative) }
                guard shows(entry.name, profile: context.profile) else { continue }
                let item = await makeItem(entry, relativePath: relative, in: context)
                let version = recordedVersion(entry, path: relative, profile: context.profile)
                current[item.itemIdentifier.rawValue] = version
                if job.previous[item.itemIdentifier.rawValue] != version {
                    updated.append(item)
                }
            }
            await context.state.setSymlinks(links, in: job.directory)
            for (childID, _) in job.previous where current[childID] == nil {
                let identifier = NSFileProviderItemIdentifier(childID)
                if let path = await context.state.relativePath(for: identifier) {
                    let name = RemotePath.name(of: path)
                    if visibleNames.contains(name), !shows(name, profile: context.profile) {
                        recordDelete(identifier)
                        continue
                    }
                    let removed = await context.state.remove(path)
                    await context.state.noteDeletions(removed)
                    if scopeID == nil { reportedDeletionIDs.append(contentsOf: removed) }
                    for raw in removed { recordDelete(NSFileProviderItemIdentifier(raw)) }
                } else {
                    recordDelete(identifier)
                }
            }
            await context.state.setSnapshot(current, of: job.directoryID)
        }

        let changed = !updated.isEmpty || !deleted.isEmpty
        if changed { await context.state.bumpAnchor() }
        await context.state.flush()
        return RemoteChanges(
            updated: updated,
            deleted: deleted,
            anchor: NSFileProviderSyncAnchor(await context.state.syncAnchorData()),
            reportedDeletionIDs: reportedDeletionIDs)
    }

    // MARK: - NSFileProviderReplicatedExtension

    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
              completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        run(Progress(), { [self] in
            guard identifier != .trashContainer, identifier != .workingSet else { throw NSFileProviderError(.noSuchItem) }
            let context = try await context()
            let path = try await relativePath(for: identifier, in: context)
            let entry = try await metadata(for: path, in: context)
            return await makeItem(entry, relativePath: path, in: context)
        }) { result in
            switch result {
            case .success(let item): completionHandler(item, nil)
            case .failure(let error): completionHandler(nil, error)
            }
        }
    }

    func fetchContents(for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?,
                       request: NSFileProviderRequest,
                       completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 0)
        return run(progress, { [self] in
            let context = try await context()
            let path = try await relativePath(for: itemIdentifier, in: context)
            let remotePath = try absolute(path, in: context)
            // Throws for a link that no longer resolves inside the mount.
            _ = try await metadata(for: path, in: context)
            guard let manager = NSFileProviderManager(for: domain) else { throw NSFileProviderError(.providerNotFound) }
            let destination = try manager.temporaryDirectoryURL().appending(path: UUID().uuidString)

            var matched: RemoteEntry?
            for _ in 0..<3 {
                try Task.checkCancellation()
                let entry = try await context.session.stat(remotePath)
                guard !entry.isDirectory else { throw NSFileProviderError(.noSuchItem) }
                progress.totalUnitCount = Int64(exactly: entry.size) ?? 0
                try? FileManager.default.removeItem(at: destination)

                let transfer = await context.status.beginTransfer(name: entry.name, isUpload: false, totalBytes: progress.totalUnitCount)
                let throttle = ProgressThrottle()
                do {
                    let status = context.status
                    try await context.session.download(remotePath, to: destination) { bytes in
                        progress.completedUnitCount = bytes
                        if throttle.shouldPublish() {
                            Task { await status.updateTransfer(transfer, completedBytes: bytes) }
                        }
                    }
                    await context.status.endTransfer(transfer, error: nil)
                } catch {
                    await context.status.endTransfer(transfer, error: error)
                    try? FileManager.default.removeItem(at: destination)
                    throw error
                }

                let after = try await context.session.stat(remotePath)
                let localSize = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                if after.contentVersion == entry.contentVersion, localSize == Int64(exactly: entry.size) {
                    matched = entry
                    break
                }
            }
            guard let matched else {
                try? FileManager.default.removeItem(at: destination)
                throw NSFileProviderError(.serverUnreachable, userInfo: [
                    NSLocalizedDescriptionKey: "The file changed while it was downloading. Try again.",
                ])
            }
            // Publish the version that matches the bytes, not a stat taken after a later edit.
            return (destination, await makeItem(matched, relativePath: path, in: context))
        }) { result in
            switch result {
            case .success(let (url, item)): completionHandler(url, item, nil)
            case .failure(let error): completionHandler(nil, nil, error)
            }
        }
    }

    func createItem(basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields, contents url: URL?,
                    options: NSFileProviderCreateItemOptions = [], request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 0)
        return run(progress, writing: true, { [self] in
            let context = try await context()
            let contentType = itemTemplate.contentType ?? .data
            if contentType.conforms(to: .symbolicLink) {
                throw NSFileProviderError(.cannotSynchronize)
            }
            let isFolder = contentType.conforms(to: .folder) || contentType.conforms(to: .directory)
            let parent = try await relativePath(for: itemTemplate.parentItemIdentifier, in: context)

            if options.contains(.mayAlreadyExist) {
                let existingPath = try Self.childPath(parent, itemTemplate.filename)
                if let existing = try await existingItem(at: existingPath, in: context), existing.isDirectory == isFolder {
                    // Adopt the server item only when it is provably the same: a folder, or a file
                    // with identical bytes. Anything else falls through and is uploaded beside it,
                    // so a local edit is never replaced by the server copy.
                    let sameBytes: Bool
                    if let url, !isFolder {
                        sameBytes = try await remoteFile(existingPath, matches: url, size: existing.size, in: context)
                    } else {
                        sameBytes = true
                    }
                    if sameBytes {
                        let item = await makeItem(existing, relativePath: existingPath, in: context)
                        return AppliedItem(item: item, fetchContent: url == nil && !isFolder)
                    }
                }
            }

            let path = try await claimUniquePath(in: parent, preferredName: itemTemplate.filename, context: context)
            do {
                let remotePath = try absolute(path, in: context)
                if isFolder {
                    try await context.session.createDirectory(remotePath)
                } else {
                    try await upload(url, to: remotePath, name: RemotePath.name(of: path), progress: progress, context: context)
                    if fields.contains(.contentModificationDate), let date = itemTemplate.contentModificationDate ?? nil {
                        try? await context.session.setModificationDate(date, for: remotePath)
                    }
                    if itemTemplate.fileSystemFlags?.contains(.userExecutable) == true {
                        let created = try await context.session.stat(remotePath)
                        try? await context.session.setPermissions(created.permissions | 0o111, for: remotePath)
                    }
                }

                let entry = try await context.session.stat(remotePath)
                let item = await makeItem(entry, relativePath: path, in: context)
                await context.state.updateChild(item.itemIdentifier, version: recordedVersion(entry, path: path, profile: context.profile), in: item.parentItemIdentifier)
                await context.state.flush()
                await releaseClaim(path)
                return AppliedItem(item: item, fetchContent: false)
            } catch {
                await releaseClaim(path)
                throw error
            }
        }) { result in
            switch result {
            case .success(let applied): completionHandler(applied.item, [], applied.fetchContent, nil)
            case .failure(let error): completionHandler(nil, [], false, error)
            }
        }
    }

    func modifyItem(_ item: NSFileProviderItem, baseVersion version: NSFileProviderItemVersion, changedFields: NSFileProviderItemFields,
                    contents newContents: URL?, options: NSFileProviderModifyItemOptions = [], request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 0)
        return run(progress, writing: true, { [self] in
            let context = try await context()
            var path = try await relativePath(for: item.itemIdentifier, in: context)
            let oldParentID = await context.state.identifier(for: Self.parent(of: path))
            var current = try await metadata(for: path, in: context)
            var fetchContent = false
            var claimed: String?
            do {
            if !path.isEmpty, changedFields.contains(.filename) || changedFields.contains(.parentItemIdentifier) {
                let newParent = try await relativePath(for: item.parentItemIdentifier, in: context)
                let proposed = try Self.childPath(newParent, item.filename)
                if proposed != path {
                    if proposed.hasPrefix(path + "/") {
                        throw NSFileProviderError(.cannotSynchronize, userInfo: [
                            NSLocalizedDescriptionKey: "A folder can't be moved into itself.",
                        ])
                    }
                    let target = try await claimUniquePath(in: newParent, preferredName: item.filename, context: context)
                    claimed = target
                    try await context.session.rename(try absolute(path, in: context), to: try absolute(target, in: context))
                    await context.state.move(from: path, to: target)
                    await context.state.updateChild(item.itemIdentifier, version: nil, in: oldParentID)
                    path = target
                }
            }
            let remotePath = try absolute(path, in: context)

            // Uploads replace the destination file, so writing to the link's own path would
            // turn the link into a regular file. Write to the target it resolves to instead.
            var contentPath = remotePath
            if current.isSymlink, changedFields.contains(.contents) {
                guard let link = try await context.session.resolveLink(remotePath) else {
                    throw NSFileProviderError(.noSuchItem)
                }
                contentPath = link.target
            }
            if changedFields.contains(.contents), !current.isDirectory {
                guard newContents != nil else {
                    throw NSFileProviderError(.cannotSynchronize, userInfo: [
                        NSLocalizedDescriptionKey: "The new file contents were missing, so nothing was uploaded.",
                    ])
                }
                if !Self.contentMatches(current, version) {
                    if options.contains(.failOnConflict) {
                        throw NSFileProviderError(.cannotSynchronize, userInfo: [
                            NSLocalizedDescriptionKey: "The file changed on the server.",
                        ])
                    }
                    // Keep the server bytes as the item Finder is editing, and upload the local
                    // edit beside them. fetchContent makes Finder replace the stale local bytes.
                    try await uploadConflictCopy(newContents, of: path, progress: progress, context: context)
                    fetchContent = true
                } else {
                    try await upload(newContents, to: contentPath, name: item.filename, progress: progress, context: context)
                    if let date = item.contentModificationDate ?? nil {
                        try? await context.session.setModificationDate(date, for: contentPath)
                    }
                }
            } else if changedFields.contains(.contentModificationDate), let date = item.contentModificationDate ?? nil {
                try? await context.session.setModificationDate(date, for: remotePath)
            }

            if changedFields.contains(.fileSystemFlags), !current.isDirectory, !current.isSymlink, let flags = item.fileSystemFlags {
                current = try await context.session.stat(remotePath)
                let readBits = current.permissions & 0o444
                let permissions = flags.contains(.userExecutable)
                    ? current.permissions | (readBits >> 2)
                    : current.permissions & ~0o111
                if permissions != current.permissions {
                    try? await context.session.setPermissions(permissions, for: remotePath)
                }
            }

            let entry = current.isSymlink
                ? try await metadata(for: path, in: context)
                : try await context.session.stat(remotePath)
            let updated = await makeItem(entry, relativePath: path, in: context)
            await context.state.updateChild(updated.itemIdentifier, version: recordedVersion(entry, path: path, profile: context.profile), in: updated.parentItemIdentifier)
            await context.state.flush()
            await releaseClaim(claimed)
            return AppliedItem(item: updated, fetchContent: fetchContent)
            } catch {
                await releaseClaim(claimed)
                throw error
            }
        }) { result in
            switch result {
            case .success(let applied): completionHandler(applied.item, [], applied.fetchContent, nil)
            case .failure(let error): completionHandler(nil, [], false, error)
            }
        }
    }

    func deleteItem(identifier: NSFileProviderItemIdentifier, baseVersion version: NSFileProviderItemVersion,
                    options: NSFileProviderDeleteItemOptions = [], request: NSFileProviderRequest,
                    completionHandler: @escaping (Error?) -> Void) -> Progress {
        run(Progress(), writing: true, { [self] in
            guard identifier != .rootContainer else { throw NSFileProviderError(.deletionRejected) }
            let context = try await context()
            let path = try await relativePath(for: identifier, in: context)
            let remotePath = try absolute(path, in: context)
            let parentID = await context.state.identifier(for: Self.parent(of: path))

            if await context.state.isSymlink(path) {
                // Unlink only. Never resolve the link, so its target is never touched.
                try await context.session.removeFile(remotePath)
                await context.status.log("Deleted \(RemotePath.name(of: path))")
                let removed = await context.state.remove(path)
                await context.state.noteDeletions(removed)
                await context.state.updateChild(identifier, version: nil, in: parentID)
                await context.state.flush()
                return
            }

            let entry: RemoteEntry?
            do {
                entry = try await metadata(for: path, in: context)
            } catch {
                if SFTPSession.isMissing(error) {
                    entry = nil
                } else {
                    throw error
                }
            }

            if let entry {
                if !entry.isDirectory, !Self.contentMatches(entry, version) {
                    throw NSFileProviderError(.deletionRejected, userInfo: [
                        NSLocalizedDescriptionKey: "The file changed on the server, so it was not deleted.",
                    ])
                }
                if entry.isDirectory {
                    let recursive = options.contains(.recursive)
                    do {
                        try await context.session.removeDirectory(remotePath, recursive: recursive)
                    } catch {
                        if !recursive, SFTPSession.statusCode(error) == .failure {
                            throw NSFileProviderError(.directoryNotEmpty)
                        }
                        throw error
                    }
                } else {
                    try await context.session.removeFile(remotePath)
                }
                await context.status.log("Deleted \(entry.name)")
            }
            let removed = await context.state.remove(path)
            await context.state.noteDeletions(removed)
            await context.state.updateChild(identifier, version: nil, in: parentID)
            await context.state.flush()
            if removed.count > 1 {
                try? await NSFileProviderManager(for: domain)?.signalEnumerator(for: .workingSet)
            }
        }) { result in
            switch result {
            case .success: completionHandler(nil)
            case .failure(let error): completionHandler(error)
            }
        }
    }

    func performAction(identifier: NSFileProviderExtensionActionIdentifier,
                       onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier],
                       completionHandler: @escaping (Error?) -> Void) -> Progress {
        run(Progress(), { [self] in
            try await applyFinderAction(identifier, to: itemIdentifiers)
        }) { result in
            switch result {
            case .success: completionHandler(nil)
            case .failure(let error): completionHandler(error)
            }
        }
    }

    private func applyFinderAction(_ identifier: NSFileProviderExtensionActionIdentifier,
                                   to itemIdentifiers: [NSFileProviderItemIdentifier]) async throws {
        let name = identifier.rawValue
        let removing = name == Self.removeDownloadAction
        let keeping = name == Self.keepDownloadedAction
        guard removing || keeping else {
            throw NSFileProviderError(.cannotSynchronize, userInfo: [
                NSLocalizedDescriptionKey: "Finder asked for an action Saddle doesn't provide.",
            ])
        }
        let context = try await context()
        var pins = DownloadPins.load(from: DownloadPins.fileURL(profileID: context.profile.id))
        var parents = Set<NSFileProviderItemIdentifier>()
        for identifier in itemIdentifiers {
            let path = try await relativePath(for: identifier, in: context)
            if removing {
                pins.release(path)
            } else {
                pins.pin(path)
            }
            parents.insert(await context.state.identifier(for: Self.parent(of: path)))
        }
        try pins.save(to: DownloadPins.fileURL(profileID: context.profile.id))
        forgetCachedPins()
        guard let manager = NSFileProviderManager(for: domain) else { return }
        try? await manager.signalEnumerator(for: .workingSet)
        for parent in parents where parent != .workingSet {
            try? await manager.signalEnumerator(for: parent)
        }
        if removing {
            for identifier in itemIdentifiers {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    manager.evictItem(identifier: identifier) { _ in continuation.resume() }
                }
            }
        }
    }

    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        let profileID = UUID(uuidString: domain.identifier.rawValue)
        ExtensionLaunchLog.mark("enumerator requested \(containerItemIdentifier.rawValue)", profileID: profileID)
        guard profile != nil else {
            let message = "Profile missing. Container \(AppGroup.isSharedContainer ? "shared" : "private")."
            ExtensionLaunchLog.mark(message, profileID: profileID, isError: true)
            throw NSFileProviderError(.notAuthenticated, userInfo: [NSLocalizedDescriptionKey: message])
        }
        // SFTP has no trash. The system asks anyway, and logs this rejection as FP -1005.
        guard containerItemIdentifier != .trashContainer else { throw NSFileProviderError(.noSuchItem) }
        return FileProviderEnumerator(container: containerItemIdentifier, provider: self)
    }

    // MARK: - Uploads

    /// Metadata for an item. Links recorded while listing are re-resolved, and rejected if they
    /// now point outside the mount, so their versions match what the listing reported.
    private func metadata(for relativePath: String, in context: Context) async throws -> RemoteEntry {
        let remote = try absolute(relativePath, in: context)
        if !relativePath.isEmpty, await context.state.isSymlink(relativePath) {
            guard let link = try await context.session.resolveLink(remote) else {
                throw NSFileProviderError(.noSuchItem)
            }
            return link.entry
        }
        return try await context.session.stat(remote)
    }

    /// Byte-for-byte comparison of a remote file with a local one. Only downloads when the
    /// sizes already match, which is the only case where they can be equal.
    private func remoteFile(_ relativePath: String, matches localURL: URL, size: UInt64, in context: Context) async throws -> Bool {
        let localSize = (try? localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap(UInt64.init(exactly:))
        guard localSize == size else { return false }
        guard let manager = NSFileProviderManager(for: domain) else { throw NSFileProviderError(.providerNotFound) }
        let copy = try manager.temporaryDirectoryURL().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: copy) }
        try await context.session.download(try absolute(relativePath, in: context), to: copy) { _ in }
        return try Self.filesHaveSameBytes(copy, localURL)
    }

    static func filesHaveSameBytes(_ first: URL, _ second: URL) throws -> Bool {
        let a = try FileHandle(forReadingFrom: first)
        let b = try FileHandle(forReadingFrom: second)
        defer {
            try? a.close()
            try? b.close()
        }
        while true {
            let chunkA = try a.read(upToCount: 1 << 20) ?? Data()
            let chunkB = try b.read(upToCount: 1 << 20) ?? Data()
            if chunkA != chunkB { return false }
            if chunkA.isEmpty { return true }
        }
    }

    private func existingItem(at relativePath: String, in context: Context) async throws -> RemoteEntry? {
        do {
            return try await context.session.stat(try absolute(relativePath, in: context))
        } catch {
            if SFTPSession.isMissing(error) { return nil }
            throw error
        }
    }

    private func upload(_ localURL: URL?, to remotePath: String, name: String, progress: Progress, context: Context) async throws {
        let size = localURL.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } ?? 0
        progress.totalUnitCount = Int64(size)
        let transfer = await context.status.beginTransfer(name: name, isUpload: true, totalBytes: Int64(size))
        let throttle = ProgressThrottle()
        do {
            let status = context.status
            try await context.session.upload(from: localURL, to: remotePath) { bytes in
                progress.completedUnitCount = bytes
                if throttle.shouldPublish() {
                    Task { await status.updateTransfer(transfer, completedBytes: bytes) }
                }
            }
            await context.status.endTransfer(transfer, error: nil)
        } catch {
            await context.status.endTransfer(transfer, error: error)
            throw error
        }
    }

    private func uploadConflictCopy(_ localURL: URL?, of path: String, progress: Progress, context: Context) async throws {
        let name = RemotePath.name(of: path)
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        let stamp = Date().formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits)",
                                               timeZone: .current, calendar: .current))
        #if os(iOS)
        let host = Host.current().localizedName ?? "iPhone"
        #else
        let host = Host.current().localizedName ?? "Mac"
        #endif
        let conflictName = "\(base) (conflict from \(host) \(stamp))" + (ext.isEmpty ? "" : ".\(ext)")

        let conflictPath = try await claimUniquePath(in: Self.parent(of: path), preferredName: conflictName, context: context)
        do {
            try await upload(localURL, to: try absolute(conflictPath, in: context), name: conflictName, progress: progress, context: context)
            await releaseClaim(conflictPath)
        } catch {
            await releaseClaim(conflictPath)
            throw error
        }
        await context.status.log("Conflict on \(name): saved your version as \(RemotePath.name(of: conflictPath))")
        try? await NSFileProviderManager(for: domain)?.signalEnumerator(for: .workingSet)
    }

    /// `beforeFirstSync` means Finder has never had a server version to compare against.
    private static func contentMatches(_ entry: RemoteEntry, _ version: NSFileProviderItemVersion) -> Bool {
        let base = version.contentVersion
        if base.isEmpty || base == NSFileProviderItemVersion.beforeFirstSyncComponent { return true }
        return Data(entry.contentVersion.utf8) == base
    }

    // MARK: - Errors

    /// Translates SFTP and connection errors into File Provider errors the system understands.
    static func fileProviderError(_ error: Error, writing: Bool = false) -> Error {
        let nsError = error as NSError
        if nsError.domain == NSFileProviderErrorDomain || error is CocoaError { return error }
        if error is CancellationError { return CocoaError(.userCancelled) }

        var status: SFTPMessage.Status?
        if let direct = error as? SFTPMessage.Status { status = direct }
        if let sftpError = error as? SFTPError, case .errorStatus(let wrapped) = sftpError { status = wrapped }
        if let status {
            let info = [NSLocalizedDescriptionKey: status.message]
            switch status.errorCode {
            case .noSuchFile: return NSFileProviderError(.noSuchItem, userInfo: info)
            case .permissionDenied:
                return writing
                    ? CocoaError(.fileWriteNoPermission, userInfo: info)
                    : CocoaError(.fileReadNoPermission, userInfo: info)
            case .noConnection, .connectionLost: return NSFileProviderError(.serverUnreachable, userInfo: info)
            default:
                return NSFileProviderError(.cannotSynchronize, userInfo: info)
            }
        }
        if let sftpError = error as? SFTPError {
            switch sftpError {
            case .connectionClosed, .missingResponse:
                return NSFileProviderError(.serverUnreachable, userInfo: [
                    NSLocalizedDescriptionKey: "The connection to the server was lost.",
                ])
            default:
                break
            }
        }

        if let saddleError = error as? SaddleError {
            #if os(iOS)
            let description = ErrorDiagnostics.line(saddleError)
            #else
            let description = saddleError.localizedDescription
            #endif
            let info = [NSLocalizedDescriptionKey: description]
            switch saddleError {
            case .connectionFailed: return NSFileProviderError(.serverUnreachable, userInfo: info)
            case .notADirectory: return NSFileProviderError(.noSuchItem, userInfo: info)
            case .outsideMount: return NSFileProviderError(.cannotSynchronize, userInfo: info)
            case .missingCredentials, .authenticationFailed, .profileNotFound:
                return NSFileProviderError(.notAuthenticated, userInfo: info)
            case .unknownHostKey, .hostKeyChanged, .unsupportedKey, .knownHostsUnavailable:
                return NSFileProviderError(.cannotSynchronize, userInfo: info)
            }
        }
        #if os(iOS)
        return NSFileProviderError(.serverUnreachable, userInfo: [
            NSLocalizedDescriptionKey: ErrorDiagnostics.line(error),
        ])
        #else
        return NSFileProviderError(.serverUnreachable, userInfo: [
            NSLocalizedDescriptionKey: SFTPSession.publicDescription(of: error),
        ])
        #endif
    }
}

/// Reserves relative paths so concurrent creates don't pick the same destination.
private actor NameClaims {
    private var paths: Set<String> = []

    func claim(_ path: String) -> Bool {
        paths.insert(path).inserted
    }

    func release(_ path: String) {
        paths.remove(path)
    }
}

/// Coalesces per-chunk progress updates so a large transfer doesn't enqueue a task per write.
private final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date.distantPast

    func shouldPublish() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        guard now.timeIntervalSince(last) >= 0.25 else { return false }
        last = now
        return true
    }
}
