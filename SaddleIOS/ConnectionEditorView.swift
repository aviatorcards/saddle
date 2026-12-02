import SwiftUI

/// Edits one connection. Changes stay in a draft until the user saves.
struct ConnectionEditorView: View {
    @Environment(IOSAppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var draft: ConnectionProfile
    @State private var password = ""
    @State private var passphrase = ""
    @State private var hasStoredKey = false
    @State private var isImportingKey = false
    @State private var testResult: TestResult?
    @State private var isTesting = false
    @State private var didSave = false
    @State private var confirmDisconnect = false
    private let isNew: Bool

    private enum TestResult {
        case success(String)
        case failure(String)
    }

    init(profile: ConnectionProfile, isNew: Bool) {
        _draft = State(initialValue: profile)
        self.isNew = isNew
    }

    private var isMounted: Bool { model.mountedIDs.contains(draft.id) }

    var body: some View {
        Form {
            Section("Server") {
                TextField("Name", text: $draft.name, prompt: Text("My Server"))
                TextField("Host", text: $draft.host, prompt: Text("example.com"))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField("Port", value: $draft.port, format: .number.grouping(.never))
                    .keyboardType(.numberPad)
                TextField("Username", text: $draft.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Remote Folder", text: $draft.remotePath, prompt: Text("Home directory"))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }

            Section("Authentication") {
                Picker("Method", selection: $draft.authMethod) {
                    ForEach(AuthMethod.allCases, id: \.self) { method in
                        Text(method.title).tag(method)
                    }
                }
                switch draft.authMethod {
                case .password:
                    SecureField("Password", text: $password)
                case .privateKey:
                    LabeledContent("Private Key") {
                        VStack(alignment: .trailing, spacing: 6) {
                            if hasStoredKey {
                                Text(draft.privateKeyName ?? "Imported key")
                                    .foregroundStyle(.secondary)
                            } else if let hint = draft.privateKeyName {
                                Text("Import \(hint)")
                                    .foregroundStyle(.orange)
                            }
                            Button(hasStoredKey ? "Replace…" : "Choose…") { isImportingKey = true }
                        }
                    }
                    SecureField("Passphrase", text: $passphrase, prompt: Text("Only if the key is encrypted"))
                    Text("Ed25519 and RSA keys in OpenSSH format. The key is stored in the Keychain, not in a file.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Files") {
                Toggle("Keep all files downloaded", isOn: $draft.keepAllDownloaded)
                Text("Downloads every file in this connection and keeps it on this iPhone. Large trees use the File Provider extension's limited memory.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Advanced") {
                Stepper("Parallel Transfers: \(draft.maxConnections)", value: $draft.maxConnections, in: 1...8)
                Picker("Check for Remote Changes", selection: $draft.refreshInterval) {
                    Text("Every 15 seconds").tag(TimeInterval(15))
                    Text("Every minute").tag(TimeInterval(60))
                    Text("Every 5 minutes").tag(TimeInterval(300))
                    Text("Every 15 minutes").tag(TimeInterval(900))
                }
                Toggle("Show Hidden Files", isOn: $draft.showHiddenFiles)
            }

            if isMounted {
                Section {
                    Button("Disconnect", role: .destructive) {
                        if model.hasPendingUploads(draft) {
                            confirmDisconnect = true
                        } else {
                            Task { await model.disconnect(draft) }
                        }
                    }
                } footer: {
                    Text("Removes this server from Files, including while it is still waiting to connect.")
                }
            }

            if let testResult {
                Section {
                    switch testResult {
                    case .success(let message):
                        Label(message, systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    case .failure(let message):
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
        }
        .navigationTitle(draft.name.isEmpty ? "New Connection" : draft.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(isMounted ? "Save" : "Save and Connect") { saveAndConnect() }
                    .disabled(!draft.isValid)
            }
            ToolbarItem(placement: .bottomBar) {
                Button("Test Connection", action: test)
                    .disabled(!draft.isValid || isTesting)
            }
        }
        .sheet(isPresented: $isImportingKey) {
            ImportSSHKeySheet { text, importedPassphrase, fileName in
                storeImportedKey(text, passphrase: importedPassphrase, fileName: fileName)
            }
        }
        .onAppear(perform: loadSecrets)
        .onDisappear {
            if isNew, !didSave {
                model.discardUnsaved(draft)
            }
        }
        .confirmationDialog(
            "Disconnect \(draft.displayName)?",
            isPresented: $confirmDisconnect,
            titleVisibility: .visible
        ) {
            Button("Disconnect", role: .destructive) {
                Task { await model.disconnect(draft) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("An upload is still in progress. Disconnecting removes the location from Files.")
        }
    }

    private func loadSecrets() {
        password = SecretStore.string(for: draft.id, kind: .password) ?? ""
        passphrase = SecretStore.string(for: draft.id, kind: .passphrase) ?? ""
        hasStoredKey = SecretStore.data(for: draft.id, kind: .privateKey) != nil
    }

    private func storeSecrets() -> Bool {
        do {
            try SecretStore.setString(draft.authMethod == .password ? password : nil, for: draft.id, kind: .password)
            try SecretStore.setString(draft.authMethod == .privateKey ? passphrase : nil, for: draft.id, kind: .passphrase)
            return true
        } catch {
            testResult = .failure(error.localizedDescription)
            return false
        }
    }

    private func storeImportedKey(_ text: String, passphrase importedPassphrase: String, fileName: String) {
        do {
            try SecretStore.setString(text, for: draft.id, kind: .privateKey)
            draft.privateKeyName = fileName
            passphrase = importedPassphrase
            hasStoredKey = true
            testResult = nil
        } catch {
            testResult = .failure(error.localizedDescription)
        }
    }

    private func test() {
        guard storeSecrets() else { return }
        isTesting = true
        testResult = nil
        let profile = draft
        Task {
            defer { isTesting = false }
            do {
                let root = try await model.verify(profile)
                testResult = .success("Connected. Remote folder: \(root)")
            } catch is CancellationError {
                testResult = nil
            } catch {
                testResult = .failure(error.localizedDescription)
            }
        }
    }

    private func saveAndConnect() {
        guard storeSecrets() else { return }
        didSave = true
        model.save(draft)
        if !isMounted {
            let profile = draft
            Task { await model.connect(profile) }
        }
        dismiss()
    }
}
