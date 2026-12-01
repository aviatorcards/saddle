import SwiftUI

/// First-time host key approval, and a mismatch prompt that will not replace the pin
/// until the user types the host identifier.
///
/// Adapted from CoffeeSSH (https://github.com/aviatorcards/CoffeeSSH),
/// Copyright (C) 2026 Tristan, GPL-3.0, `HostKeyVerificationSheet`. Modified to
/// call Saddle's `KnownHosts` store. The File Provider extension never presents this
/// sheet; it keeps refusing unknown and changed keys on its own.
struct HostKeyVerificationSheet: View {
    let prompt: HostKeyPrompt
    let onResolve: (Bool) -> Void

    @State private var hostConfirmationInput = ""
    @State private var copiedFingerprint = false

    private var canReplace: Bool {
        HostKeyConfirmation.matches(hostConfirmationInput, expectedHost: prompt.hostIdentifier)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    if prompt.isMismatch {
                        mismatchWarning
                    } else {
                        Text("This is the first time connecting to this host. Confirm that the SHA-256 fingerprint matches your server before trusting it.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    fingerprintSection
                    if prompt.isMismatch {
                        mismatchConfirmation
                    }
                    actions
                        .padding(.top, 4)
                }
                .padding()
            }
            .navigationTitle("SSH Security")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents(prompt.isMismatch ? [.large] : [.medium, .large])
        .interactiveDismissDisabled(prompt.isMismatch)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: prompt.isMismatch ? "exclamationmark.shield.fill" : "checkmark.shield")
                .font(.system(size: 36))
                .foregroundStyle(prompt.isMismatch ? .red : .teal)
            VStack(alignment: .leading, spacing: 4) {
                Text(prompt.isMismatch ? "Host Key Changed!" : "Verify Server Host Key")
                    .font(.headline)
                    .foregroundStyle(prompt.isMismatch ? .red : .primary)
                Text(prompt.hostIdentifier)
                    .font(.subheadline.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var mismatchWarning: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("POSSIBLE MAN-IN-THE-MIDDLE ATTACK", systemImage: "exclamationmark.triangle.fill")
                .font(.caption.weight(.bold))
                .foregroundStyle(.red)
            Text("This server presented a different SSH host key than the one Saddle has pinned. Reject this connection unless you intentionally reinstalled the server or rotated its host keys.")
                .font(.callout)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.14))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.red.opacity(0.45), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var fingerprintSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let expected = prompt.previousFingerprint {
                Text("Previously Trusted Fingerprint")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                fingerprintBox(expected, tinted: false)
            }

            HStack {
                Text(prompt.isMismatch ? "New Server Fingerprint (Untrusted)" : "SHA-256 Fingerprint")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(prompt.isMismatch ? .red : .secondary)
                Spacer()
                Button {
                    ClipboardHelper.copy(prompt.fingerprint)
                    copiedFingerprint = true
                } label: {
                    Label(copiedFingerprint ? "Copied" : "Copy", systemImage: copiedFingerprint ? "checkmark" : "doc.on.doc")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.borderless)
            }
            fingerprintBox(prompt.fingerprint, tinted: prompt.isMismatch)
        }
    }

    private func fingerprintBox(_ text: String, tinted: Bool) -> some View {
        Text(text)
            .font(.system(.caption, design: .monospaced))
            .textSelection(.enabled)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(tinted ? Color.red.opacity(0.10) : Color.secondary.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var mismatchConfirmation: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("To replace the trusted host key, type \(prompt.hostIdentifier) below:")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            TextField(prompt.hostIdentifier, text: $hostConfirmationInput)
                .font(.system(.body, design: .monospaced))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .textFieldStyle(.roundedBorder)
        }
        .padding(.top, 4)
    }

    @ViewBuilder
    private var actions: some View {
        if prompt.isMismatch {
            SaddleGlassGroup(spacing: 10) {
                VStack(spacing: 10) {
                    Button {
                        onResolve(false)
                    } label: {
                        Label("Reject & Disconnect", systemImage: "xmark.shield.fill")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .saddleGlassButton(prominent: true, fallback: .borderedProminent)

                    Button(role: .destructive) {
                        onResolve(true)
                    } label: {
                        Text("Replace Trusted Key & Connect")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .saddleGlassButton(prominent: false, fallback: .bordered)
                    .disabled(!canReplace)
                }
            }
        } else {
            SaddleGlassGroup(spacing: 12) {
                HStack(spacing: 12) {
                    Button("Reject", role: .cancel) {
                        onResolve(false)
                    }
                    .frame(maxWidth: .infinity)
                    .saddleGlassButton(prominent: false, fallback: .bordered)

                    Button("Trust & Connect") {
                        onResolve(true)
                    }
                    .frame(maxWidth: .infinity)
                    .saddleGlassButton(prominent: true, fallback: .borderedProminent)
                }
            }
        }
    }
}

struct HostKeyPrompt: Identifiable, Equatable {
    let id = UUID()
    let host: String
    let port: Int
    let fingerprint: String
    let previousFingerprint: String?
    let openSSHKey: String

    var hostIdentifier: String { KnownHosts.key(host: host, port: port) }
    var isMismatch: Bool { previousFingerprint != nil }
}
