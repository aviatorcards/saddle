import SwiftUI
import UniformTypeIdentifiers

struct EditorRoute: Identifiable, Hashable, Sendable {
    var profile: ConnectionProfile
    var isNew: Bool
    var id: UUID { profile.id }
}

struct ConnectionListView: View {
    @Environment(IOSAppModel.self) private var model
    @State private var editing: EditorRoute?
    @State private var isImportingConfig = false
    @State private var pendingDelete: ConnectionProfile?
    @State private var pendingDisconnect: ConnectionProfile?

    var body: some View {
        NavigationStack {
            Group {
                if model.profiles.isEmpty {
                    ContentUnavailableView {
                        Label("No Connections", systemImage: "externaldrive.connected.to.line.below")
                    } description: {
                        Text("Add an SFTP server. It shows up as a location in the Files app.")
                    } actions: {
                        Button("Add Connection", action: addProfile)
                            .saddleGlassButton(prominent: true, fallback: .automatic)
                    }
                } else {
                    List {
                        Section("Connections") {
                            ForEach(model.profiles) { profile in
                                ConnectionRow(
                                    profile: profile,
                                    onEdit: { editing = EditorRoute(profile: profile, isNew: false) },
                                    onDisconnect: { requestDisconnect(profile) })
                                    .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                        if model.mountedIDs.contains(profile.id) {
                                            Button("Disconnect", role: .destructive) { requestDisconnect(profile) }
                                        }
                                    }
                                    .swipeActions(edge: .trailing) {
                                        Button("Delete", role: .destructive) { pendingDelete = profile }
                                    }
                                    .contextMenu {
                                        if model.mountedIDs.contains(profile.id) {
                                            Button("Disconnect", role: .destructive) { requestDisconnect(profile) }
                                            Button("Show in Files") { Task { await model.openInFiles(profile) } }
                                            Divider()
                                        }
                                        Button("Delete", role: .destructive) { pendingDelete = profile }
                                    }
                            }
                        }
                        if !model.activeTransfers.isEmpty {
                            Section("Transfers") {
                                ForEach(model.activeTransfers, id: \.transfer.id) { item in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Label(item.transfer.name, systemImage: item.transfer.isUpload ? "arrow.up.circle" : "arrow.down.circle")
                                            .font(.caption)
                                        ProgressView(value: item.transfer.fraction)
                                        Text("\(item.transfer.completedBytes.formatted(.byteCount(style: .file))) of \(item.transfer.totalBytes.formatted(.byteCount(style: .file)))")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        if !model.activity.isEmpty {
                            Section("Recent Activity") {
                                ForEach(model.activity.prefix(8)) { entry in
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(entry.message)
                                            .font(.caption)
                                        Text(entry.date.formatted(.relative(presentation: .named)))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Saddle")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    NavigationLink {
                        IOSSettingsView()
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Settings")
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("Refresh", systemImage: "arrow.clockwise") {
                        Task { await model.refreshAll() }
                    }
                    Menu("Add", systemImage: "plus") {
                        Button("New Connection", action: addProfile)
                        Button("Import SSH Config…") { isImportingConfig = true }
                    }
                }
            }
            .navigationDestination(item: $editing) { route in
                ConnectionEditorView(profile: route.profile, isNew: route.isNew)
            }
        }
        .fileImporter(isPresented: $isImportingConfig, allowedContentTypes: [.item, .plainText]) { result in
            importConfig(result)
        }
        .confirmationDialog(
            "Delete \(pendingDelete?.displayName ?? "connection")?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { profile in
            Button("Delete", role: .destructive) {
                Task { await model.delete(profile) }
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: { _ in
            Text("This removes the server from Files and deletes its saved password or key from the Keychain.")
        }
        .confirmationDialog(
            "Disconnect \(pendingDisconnect?.displayName ?? "this server")?",
            isPresented: Binding(get: { pendingDisconnect != nil }, set: { if !$0 { pendingDisconnect = nil } }),
            titleVisibility: .visible,
            presenting: pendingDisconnect
        ) { profile in
            Button("Disconnect", role: .destructive) {
                Task { await model.disconnect(profile) }
                pendingDisconnect = nil
            }
            Button("Cancel", role: .cancel) { pendingDisconnect = nil }
        } message: { _ in
            Text("An upload is still in progress. Disconnecting removes the location from Files.")
        }
    }

    private func requestDisconnect(_ profile: ConnectionProfile) {
        if model.hasPendingUploads(profile) {
            pendingDisconnect = profile
        } else {
            Task { await model.disconnect(profile) }
        }
    }

    private func addProfile() {
        var profile = ConnectionProfile()
        profile.name = ""
        profile.port = model.settings.defaultPort
        profile.username = suggestedUsername()
        profile.remotePath = model.settings.defaultRemotePath
        profile.maxConnections = model.settings.defaultParallelTransfers
        profile.refreshInterval = model.settings.defaultRefreshInterval
        profile.showHiddenFiles = model.settings.defaultShowHiddenFiles
        profile.keepAllDownloaded = model.settings.defaultKeepAllDownloaded
        editing = EditorRoute(profile: profile, isNew: true)
    }

    /// `NSUserName()` on iPhone is often "mobile", which is not an SSH user.
    private func suggestedUsername() -> String {
        let stored = model.settings.defaultUsername.trimmingCharacters(in: .whitespaces)
        if stored.isEmpty || stored == "mobile" { return "" }
        return stored
    }

    private func importConfig(_ result: Result<URL, Error>) {
        do {
            let url = try result.get()
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            let profiles = SSHConfigImporter.profiles(fromConfig: try String(contentsOf: url, encoding: .utf8))
            let count = model.importProfiles(profiles)
            model.showNotice(
                title: count == 0 ? "No new hosts found" : "Imported \(count) connection\(count == 1 ? "" : "s")",
                message: count == 0
                    ? "All concrete Host entries in that file are already saved."
                    : "Hosts that use an IdentityFile still need their private key imported in each connection.")
        } catch {
            model.showNotice(title: "Couldn't import SSH config", message: error.localizedDescription)
        }
    }
}

private struct ConnectionRow: View {
    @Environment(IOSAppModel.self) private var model
    let profile: ConnectionProfile
    let onEdit: () -> Void
    let onDisconnect: () -> Void

    var body: some View {
        let state = model.state(for: profile)
        HStack(spacing: 10) {
            Button(action: onEdit) {
                HStack(spacing: 10) {
                    StatusDot(state: state)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(profile.displayName)
                            .foregroundStyle(.primary)
                        Text(subtitle(for: state))
                            .font(.caption)
                            .foregroundStyle(isError(state) ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                            .lineLimit(2)
                    }
                    Spacer(minLength: 0)
                }
            }
            .buttonStyle(.plain)
            trailing
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var trailing: some View {
        let state = model.state(for: profile)
        switch state {
        case .connecting:
            HStack(spacing: 8) {
                ProgressView()
                Button("Disconnect", role: .destructive, action: onDisconnect)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        case .disconnected:
            Button("Connect") { Task { await model.connect(profile) } }
                .buttonStyle(.bordered)
                .controlSize(.small)
        case .error where model.needsHostKeyReview(profile):
            HStack(spacing: 8) {
                Button("Review") { Task { await model.connect(profile) } }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                if model.mountedIDs.contains(profile.id) {
                    Button("Disconnect", role: .destructive, action: onDisconnect)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        case .error where !model.mountedIDs.contains(profile.id):
            Button("Retry") { Task { await model.connect(profile) } }
                .buttonStyle(.bordered)
                .controlSize(.small)
        default:
            HStack(spacing: 8) {
                Button("Disconnect", role: .destructive, action: onDisconnect)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Menu {
                    Button("Show in Files") { Task { await model.openInFiles(profile) } }
                    Button("Refresh") { Task { await model.refresh(profile) } }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
    }

    private func subtitle(for state: ConnectionState) -> String {
        switch state {
        case .error(let message): message
        case .connecting: model.statuses[profile.id]?.message ?? "Connecting…"
        case .syncing: "Syncing…"
        default: "\(profile.username)@\(profile.host)"
        }
    }

    private func isError(_ state: ConnectionState) -> Bool {
        if case .error = state { return true }
        return false
    }
}

private struct StatusDot: View {
    let state: ConnectionState

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .accessibilityLabel(label)
    }

    private var color: Color {
        switch state {
        case .disconnected: .secondary.opacity(0.4)
        case .connecting, .syncing: .blue
        case .connected: .green
        case .error: .red
        }
    }

    private var label: String {
        switch state {
        case .disconnected: "Disconnected"
        case .connecting: "Connecting"
        case .syncing: "Syncing"
        case .connected: "Connected"
        case .error: "Error"
        }
    }
}
