import FileProvider
import os

/// Lists remote directories, and reports remote changes.
///
/// On macOS the system only asks the working set for changes, so it acts as the global
/// change feed: each poll re-lists every directory Finder has enumerated and diffs it
/// against the stored snapshot. The anchor stays put until that diff actually changes,
/// so the system does not re-list on a tight loop between the app's refresh signals.
///
/// On iOS the Files app asks the open folder. That poll re-lists only that folder and
/// uses the same anchor, so a pull to refresh sees remote edits.
final class FileProviderEnumerator: NSObject, NSFileProviderEnumerator {
    private let container: NSFileProviderItemIdentifier
    private let provider: FileProviderExtension
    private let tasksLock = NSLock()
    private var tasks: [Task<Void, Never>] = []

    #if !os(iOS)
    /// Directory enumerators are not the change feed. A constant anchor keeps the system
    /// from calling `enumerateChanges` on them forever.
    private static let directoryAnchor = NSFileProviderSyncAnchor(Data("saddle-directory".utf8))
    #endif

    init(container: NSFileProviderItemIdentifier, provider: FileProviderExtension) {
        self.container = container
        self.provider = provider
        super.init()
    }

    func invalidate() {
        tasksLock.lock()
        let pending = tasks
        tasks.removeAll()
        tasksLock.unlock()
        pending.forEach { $0.cancel() }
    }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        ExtensionLaunchLog.mark("enumerate items entered \(container.rawValue)")
        // Items enter the working set through directory enumeration, so it starts empty.
        guard container != .workingSet else {
            observer.finishEnumerating(upTo: nil)
            ExtensionLaunchLog.mark("enumerate items finished working set")
            return
        }

        let container = container
        let provider = provider
        let pageSize = DirectoryPage.size(suggested: observer.suggestedPageSize == 0 ? nil : observer.suggestedPageSize)
        let start = DirectoryPage.offset(from: page.rawValue)
        track(Task {
            do {
                var collected: [FileProviderItem] = []
                var nextOffset: Int? = start
                // A raw page can be mostly hidden names. Keep reading until this Finder page
                // is full or the directory ends, and don't skip items that didn't fit.
                while collected.count < pageSize {
                    let previous = nextOffset
                    let listed = try await provider.listPage(in: container, offset: nextOffset ?? start, limit: pageSize - collected.count)
                    collected.append(contentsOf: listed.items)
                    nextOffset = listed.nextOffset
                    if nextOffset == nil || nextOffset == previous { break }
                }
                if !collected.isEmpty {
                    observer.didEnumerate(collected)
                }
                if let nextOffset {
                    observer.finishEnumerating(upTo: NSFileProviderPage(rawValue: DirectoryPage.token(forOffset: nextOffset)))
                    ExtensionLaunchLog.mark("enumerate items page \(collected.count)")
                } else {
                    observer.finishEnumerating(upTo: nil)
                    ExtensionLaunchLog.mark("enumerate items finished \(collected.count)")
                    await provider.finishListing(in: container)
                }
            } catch {
                let line = ErrorDiagnostics.line(error)
                ExtensionLaunchLog.mark("enumerate items failed \(line)", isError: true)
                FileProviderExtension.log.error("enumerate \(container.rawValue, privacy: .public) failed: \(line, privacy: .public)")
                observer.finishEnumeratingWithError(FileProviderExtension.fileProviderError(error))
            }
        })
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        ExtensionLaunchLog.mark("enumerate changes entered \(container.rawValue)")
        #if os(iOS)
        let provider = provider
        let container = container
        track(Task {
            do {
                let scope: NSFileProviderItemIdentifier? = container == .workingSet ? nil : container
                let changes = try await provider.pollRemoteChanges(scope: scope)
                if !changes.updated.isEmpty { observer.didUpdate(changes.updated) }
                if !changes.deleted.isEmpty { observer.didDeleteItems(withIdentifiers: changes.deleted) }
                observer.finishEnumeratingChanges(upTo: changes.anchor, moreComing: false)
                await provider.acknowledgeDeletions(changes.reportedDeletionIDs)
            } catch {
                FileProviderExtension.log.error("change poll failed: \(error.localizedDescription, privacy: .public)")
                observer.finishEnumeratingWithError(FileProviderExtension.fileProviderError(error))
            }
        })
        #else
        guard container == .workingSet else {
            observer.finishEnumeratingChanges(upTo: Self.directoryAnchor, moreComing: false)
            return
        }

        let provider = provider
        track(Task {
            do {
                let changes = try await provider.pollRemoteChanges()
                if !changes.updated.isEmpty { observer.didUpdate(changes.updated) }
                if !changes.deleted.isEmpty { observer.didDeleteItems(withIdentifiers: changes.deleted) }
                observer.finishEnumeratingChanges(upTo: changes.anchor, moreComing: false)
                await provider.acknowledgeDeletions(changes.reportedDeletionIDs)
            } catch {
                FileProviderExtension.log.error("working set poll failed: \(error.localizedDescription, privacy: .public)")
                observer.finishEnumeratingWithError(FileProviderExtension.fileProviderError(error))
            }
        })
        #endif
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        #if os(iOS)
        let provider = provider
        track(Task {
            completionHandler(await provider.currentAnchor())
        })
        #else
        guard container == .workingSet else {
            completionHandler(Self.directoryAnchor)
            return
        }
        let provider = provider
        track(Task {
            completionHandler(await provider.currentAnchor())
        })
        #endif
    }

    private func track(_ task: Task<Void, Never>) {
        tasksLock.lock()
        tasks.append(task)
        tasksLock.unlock()
    }
}
