import SwiftUI
import UniformTypeIdentifiers

/// Imports an OpenSSH private key from Files or the clipboard, then checks that Saddle can read it.
///
/// The layout follows CoffeeSSH's `ImportSSHKeySheet` (https://github.com/aviatorcards/CoffeeSSH,
/// Copyright (C) 2026 Tristan, GPL-3.0). Parsing stays in Citadel via `SFTPSession.keyAuthentication`,
/// which already accepts Ed25519 and RSA keys, including passphrase-encrypted ones. The key text
/// is returned to the caller and stored in the Keychain. Nothing is written beside that.
struct ImportSSHKeySheet: View {
    @Environment(\.dismiss) private var dismiss

    let onImport: (String, String, String) -> Void

    @State private var pemText = ""
    @State private var passphrase = ""
    @State private var showFileImporter = false
    @State private var selectedFileName: String?
    @State private var errorMessage: String?
    @State private var isChecking = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SaddleGlassGroup(spacing: 12) {
                        HStack(spacing: 12) {
                            Button {
                                showFileImporter = true
                            } label: {
                                Label("Choose from Files", systemImage: "folder.badge.plus")
                                    .frame(maxWidth: .infinity)
                            }
                            .saddleGlassButton(prominent: true, fallback: .borderedProminent)

                            Button {
                                if let pasted = ClipboardHelper.paste(), !pasted.isEmpty {
                                    pemText = pasted
                                    selectedFileName = "Clipboard"
                                    errorMessage = nil
                                }
                            } label: {
                                Label("Paste", systemImage: "doc.on.clipboard")
                                    .frame(maxWidth: .infinity)
                            }
                            .saddleGlassButton(prominent: false, fallback: .bordered)
                        }
                    }
                    .padding(.vertical, 2)
                    .saddleClearListRowOnGlass()

                    if let selectedFileName {
                        LabeledContent("Source", value: selectedFileName)
                            .font(.caption)
                    }
                } header: {
                    Text("Key Source")
                } footer: {
                    Text("Choose an OpenSSH private key (Ed25519 or RSA), for example id_ed25519, from On My iPhone, iCloud Drive, or AirDrop. You can also paste it. The key is copied into the Keychain.")
                }

                Section("Private Key") {
                    TextEditor(text: $pemText)
                        .font(.system(.caption2, design: .monospaced))
                        .frame(minHeight: 130)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }

                Section("Passphrase") {
                    SecureField("Only if the key is encrypted", text: $passphrase)
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Import SSH Key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        checkAndImport()
                    } label: {
                        if isChecking {
                            ProgressView()
                        } else {
                            Text("Import")
                        }
                    }
                    .disabled(pemText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isChecking)
                }
            }
            .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.data, .plainText, .item]) { result in
                handlePickedFile(result)
            }
        }
    }

    private func handlePickedFile(_ result: Result<URL, Error>) {
        do {
            let url = try result.get()
            let didAccess = url.startAccessingSecurityScopedResource()
            defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
            let data = try Data(contentsOf: url)
            guard let content = String(data: data, encoding: .utf8) else {
                errorMessage = "Selected file is not valid UTF-8 text."
                return
            }
            selectedFileName = url.lastPathComponent
            pemText = content
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func checkAndImport() {
        let raw = pemText.trimmingCharacters(in: .whitespacesAndNewlines)
        let password = passphrase
        let name = selectedFileName ?? "Imported key"
        guard raw.contains("PRIVATE KEY") else {
            errorMessage = "That doesn't look like a private key. Choose the file without the .pub extension."
            return
        }
        errorMessage = nil
        isChecking = true
        let passphraseData = password.isEmpty ? nil : Data(password.utf8)
        Task {
            do {
                try await Task.detached {
                    try Self.validate(raw: raw, passphrase: passphraseData)
                }.value
                isChecking = false
                onImport(raw, password, name)
                dismiss()
            } catch {
                isChecking = false
                errorMessage = error.localizedDescription
            }
        }
    }

    private nonisolated static func validate(raw: String, passphrase: Data?) throws {
        _ = try SFTPSession.keyAuthentication(username: "saddle", keyText: raw, passphrase: passphrase)
    }
}
