import SwiftUI

struct IOSSettingsView: View {
    private enum Tab: Hashable {
        case general, defaults, knownHosts, advanced
    }

    @State private var selectedTab: Tab = .general

    var body: some View {
        TabView(selection: $selectedTab) {
            GeneralSettingsTab()
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(Tab.general)
            ConnectionDefaultsTab()
                .tabItem { Label("Defaults", systemImage: "server.rack") }
                .tag(Tab.defaults)
            KnownHostsTab()
                .tabItem { Label("Known Hosts", systemImage: "lock.shield") }
                .tag(Tab.knownHosts)
            AdvancedSettingsTab()
                .tabItem { Label("Advanced", systemImage: "slider.horizontal.3") }
                .tag(Tab.advanced)
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct GeneralSettingsTab: View {
    @Environment(IOSAppModel.self) private var model
    @Environment(IOSSecuritySettings.self) private var security

    var body: some View {
        @Bindable var settings = model.settings
        @Bindable var securitySettings = security

        Form {
            Section {
                Toggle("Open in Files after connecting", isOn: $settings.openInFinderOnMount)
                Text("After a server connects, open its folder in the Files app.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Files")
            }

            Section("Notifications") {
                Toggle("Notify when connection fails", isOn: $settings.notifyOnConnectionError)
                Toggle("Notify when a server connects", isOn: $settings.notifyOnMount)
                Toggle("Notify when a server disconnects", isOn: $settings.notifyOnDisconnect)
            }

            Section {
                Toggle("Lock App with Face ID / Passcode", isOn: Binding(
                    get: { security.requireBiometricAppLock },
                    set: { newValue in
                        if newValue {
                            security.requireBiometricAppLock = true
                            return
                        }
                        Task {
                            let approved = await AppSecurityLockManager.confirmDeviceOwner(
                                reason: "Turn off the Saddle app lock.")
                            guard approved else { return }
                            security.requireBiometricAppLock = false
                        }
                    }
                ))
                Toggle("Hide Screen in App Switcher", isOn: $securitySettings.hideScreenInAppSwitcher)
            } header: {
                Text("Security")
            } footer: {
                Text("The lock covers the connection list, including the host-key prompt. Turning it off asks for Face ID or the device passcode again.")
            }
        }
    }
}

private struct ConnectionDefaultsTab: View {
    @Environment(IOSAppModel.self) private var model
    @State private var showingResetAlert = false

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                TextField("Default Port", value: $settings.defaultPort, format: .number.grouping(.never))
                    .keyboardType(.numberPad)
                TextField("Default Username", text: $settings.defaultUsername, prompt: Text("Username"))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Default Remote Folder", text: $settings.defaultRemotePath, prompt: Text("Home directory"))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Stepper("Parallel SFTP Channels: \(settings.defaultParallelTransfers)", value: $settings.defaultParallelTransfers, in: 1...8)
                Picker("Check for Remote Changes", selection: $settings.defaultRefreshInterval) {
                    Text("Every 15 seconds").tag(TimeInterval(15))
                    Text("Every minute").tag(TimeInterval(60))
                    Text("Every 5 minutes").tag(TimeInterval(300))
                    Text("Every 15 minutes").tag(TimeInterval(900))
                }
                Toggle("Show Hidden Files", isOn: $settings.defaultShowHiddenFiles)
                Toggle("Keep all files downloaded", isOn: $settings.defaultKeepAllDownloaded)
            } header: {
                Text("New Connection Defaults")
            } footer: {
                Text("These values fill in when you add a connection. Saved servers stay as they are.")
            }
            Section {
                Button("Reset Defaults") { showingResetAlert = true }
            }
        }
        .confirmationDialog("Reset Defaults?", isPresented: $showingResetAlert, titleVisibility: .visible) {
            Button("Reset", role: .destructive) { model.settings.resetToDefaults() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("New connections go back to the original defaults. Saved servers are not changed.")
        }
    }
}

private struct KnownHostsTab: View {
    @State private var entries: [KnownHosts.HostEntry] = []
    @State private var searchText = ""
    @State private var unavailable: String?
    @State private var entryToForget: KnownHosts.HostEntry?
    @State private var showingForgetAll = false
    @State private var copiedFingerprint: String?

    private var filteredEntries: [KnownHosts.HostEntry] {
        let term = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        guard !term.isEmpty else { return entries }
        return entries.filter {
            $0.host.lowercased().contains(term)
                || "\($0.port)".contains(term)
                || $0.fingerprint.lowercased().contains(term)
                || $0.keyType.lowercased().contains(term)
        }
    }

    var body: some View {
        List {
            if let unavailable {
                Section {
                    Label(unavailable, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.subheadline)
                }
            }
            if filteredEntries.isEmpty && unavailable == nil {
                ContentUnavailableView {
                    Label(entries.isEmpty ? "No Known Hosts" : "No Matches", systemImage: "lock.shield")
                } description: {
                    Text(entries.isEmpty
                         ? "Trusted SSH host keys are saved when you connect."
                         : "Nothing matches that search.")
                }
            } else {
                ForEach(filteredEntries) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(entry.port == 22 ? entry.host : "\(entry.host):\(entry.port)")
                                .font(.body.weight(.semibold))
                            Text(entry.keyType)
                                .font(.caption2)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.secondary.opacity(0.15)))
                                .foregroundStyle(.secondary)
                        }
                        Text(entry.fingerprint)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        HStack {
                            Button(copiedFingerprint == entry.fingerprint ? "Copied" : "Copy Fingerprint") {
                                ClipboardHelper.copy(entry.fingerprint)
                                copiedFingerprint = entry.fingerprint
                            }
                            .font(.caption)
                            Button("Forget", role: .destructive) { entryToForget = entry }
                                .font(.caption)
                                .disabled(unavailable != nil)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .searchable(text: $searchText, prompt: "Host or fingerprint")
        .toolbar {
            ToolbarItem(placement: .bottomBar) {
                Button("Forget All", role: .destructive) { showingForgetAll = true }
                    .disabled(entries.isEmpty || unavailable != nil)
            }
        }
        .onAppear(perform: loadEntries)
        .confirmationDialog(
            "Forget Host Key?",
            isPresented: Binding(get: { entryToForget != nil }, set: { if !$0 { entryToForget = nil } }),
            titleVisibility: .visible,
            presenting: entryToForget
        ) { entry in
            Button("Forget \(entry.host)", role: .destructive) {
                KnownHosts.forget(host: entry.host, port: entry.port)
                loadEntries()
                entryToForget = nil
            }
            Button("Cancel", role: .cancel) { entryToForget = nil }
        } message: { entry in
            Text("The next connection to \(entry.host) asks you to verify its host key again. The Files extension will refuse it until you do.")
        }
        .confirmationDialog("Forget All Known Hosts?", isPresented: $showingForgetAll, titleVisibility: .visible) {
            Button("Forget All", role: .destructive) {
                KnownHosts.forgetAll()
                loadEntries()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every saved server key is removed. The next connection asks you to verify the host key, and Files will not connect until you do.")
        }
    }

    private func loadEntries() {
        unavailable = KnownHosts.unavailabilityReason()
        entries = KnownHosts.allEntries()
    }
}

private struct AdvancedSettingsTab: View {
    @Environment(IOSAppModel.self) private var model
    @State private var showingClearLogs = false

    private var appVersion: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                LabeledContent("App Group") {
                    Text(AppGroup.iOSApplicationGroup)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Container") {
                    Text(AppGroup.isSharedContainer ? "Shared with the extension" : "Private — the extension cannot see connections")
                        .font(.caption)
                        .foregroundStyle(AppGroup.isSharedContainer ? .secondary : .red)
                }
                LabeledContent("Keychain") {
                    Text(SecretStore.diagnosticSummary)
                        .font(.caption.monospaced())
                        .foregroundStyle(SecretStore.sharesWithExtension ? .secondary : .red)
                }
                Text("Passwords and keys are written to the Keychain group above. Recent Activity includes a line from the file provider each time Files opens a connection, with the same container and keychain result.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Shared Storage")
            }

            Section {
                Toggle("Download files ahead", isOn: $settings.prefetchEnabled)
                Stepper("Up to \(settings.prefetchMaxFileMB) MB per file", value: $settings.prefetchMaxFileMB, in: 1...64)
                Stepper("Up to \(settings.prefetchMaxFolderMB) MB per folder", value: $settings.prefetchMaxFolderMB, in: 5...500)
                Text("Opening a folder can fetch small files in the background. On iPhone the extension has much less memory than on the Mac, so keep these limits modest.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Download Ahead")
            }

            Section {
                LabeledContent("Logged Events", value: "\(model.activity.count)")
                Button("Clear Activity Log", role: .destructive) { showingClearLogs = true }
                    .disabled(model.activity.isEmpty)
            }

            Section {
                LabeledContent("Version", value: appVersion)
                Text("Saddle mounts each SFTP server as a location in Files. The extension reads and writes files. This app edits connections and is the only place a host key can be trusted.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("About")
            }
        }
        .confirmationDialog("Clear Activity Log?", isPresented: $showingClearLogs, titleVisibility: .visible) {
            Button("Clear Log", role: .destructive) { model.clearActivity() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes recorded transfer and mount events. Saved connections stay.")
        }
    }
}
