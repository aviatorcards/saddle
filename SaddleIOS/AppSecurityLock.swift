import LocalAuthentication
import SwiftUI
import UIKit

/// Optional Face ID / device-passcode lock and the app-switcher cover.
///
/// Adapted from CoffeeSSH (https://github.com/aviatorcards/CoffeeSSH),
/// Copyright (C) 2026 Tristan, GPL-3.0, `AppSecurityLockManager` and the iOS shield window
/// in `ContentView.swift`. Modified to cover Saddle's connection list. The cover is its own
/// window so it sits above the host-key sheet.
@MainActor
@Observable
final class AppSecurityLockManager {
    var isLocked = false
    var isAuthenticating = false
    var authErrorMessage: String?

    private var wasBackgrounded = false
    private var didEvaluateLaunchLock = false

    func handleAppear(requireLock: Bool) {
        guard !didEvaluateLaunchLock else { return }
        didEvaluateLaunchLock = true
        if requireLock {
            isLocked = true
            Task { await authenticate() }
        }
    }

    func handleScenePhaseChange(_ newPhase: ScenePhase, requireLock: Bool) {
        switch newPhase {
        case .background:
            armLock(requireLock)
        case .inactive:
            break
        case .active:
            let shouldAuthenticate = wasBackgrounded && requireLock && isLocked && !isAuthenticating
            wasBackgrounded = false
            if shouldAuthenticate {
                Task { await authenticate() }
            }
        @unknown default:
            break
        }
    }

    func authenticate() async {
        guard !isAuthenticating else { return }
        isAuthenticating = true
        authErrorMessage = nil
        defer { isAuthenticating = false }

        let context = LAContext()
        context.localizedCancelTitle = "Cancel"
        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
            authErrorMessage = policyError?.localizedDescription ?? "Device authentication is not configured."
            isLocked = false
            return
        }

        do {
            let success = try await context.evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: "Unlock Saddle to view saved servers and keys."
            )
            if success {
                isLocked = false
                authErrorMessage = nil
            }
        } catch {
            authErrorMessage = error.localizedDescription
        }
    }

    /// Used before turning the app lock off. Returns false when the user cancels.
    static func confirmDeviceOwner(reason: String) async -> Bool {
        let context = LAContext()
        context.localizedCancelTitle = "Cancel"
        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
            return false
        }
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch {
            return false
        }
    }

    private func armLock(_ requireLock: Bool) {
        wasBackgrounded = true
        if requireLock {
            isLocked = true
            authErrorMessage = nil
        }
    }
}

@Observable
final class IOSSecuritySettings {
    private let defaults: UserDefaults

    enum Keys {
        static let lock = "ios.requireBiometricAppLock"
        static let hide = "ios.hideScreenInAppSwitcher"
    }

    var requireBiometricAppLock: Bool {
        didSet { defaults.set(requireBiometricAppLock, forKey: Keys.lock) }
    }

    var hideScreenInAppSwitcher: Bool {
        didSet { defaults.set(hideScreenInAppSwitcher, forKey: Keys.hide) }
    }

    init(userDefaults: UserDefaults = .standard) {
        defaults = userDefaults
        requireBiometricAppLock = userDefaults.bool(forKey: Keys.lock)
        hideScreenInAppSwitcher = userDefaults.bool(forKey: Keys.hide)
    }
}

private struct AppSecurityShieldView: View {
    let isLocked: Bool
    let isAuthenticating: Bool
    let authErrorMessage: String?
    let onUnlock: () -> Void

    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
            Color.black.opacity(0.65)
            VStack(spacing: 16) {
                Image(systemName: isLocked ? "lock.shield.fill" : "eye.slash.fill")
                    .font(.system(size: 46))
                    .foregroundStyle(.teal)
                Text("Saddle")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.white)
                if isLocked {
                    Text("Authentication required to view saved servers and keys.")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    if let authErrorMessage {
                        Text(authErrorMessage)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }
                    Button(action: onUnlock) {
                        Label(isAuthenticating ? "Authenticating…" : "Unlock Saddle", systemImage: "faceid")
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                    }
                    .saddleGlassButton(prominent: true, fallback: .borderedProminent)
                    .tint(.teal)
                    .disabled(isAuthenticating)
                    .padding(.top, 4)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
    }
}

final class ShieldAnchorUIView: UIView {
    var onWindowChange: (() -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChange?()
    }
}

/// Presents the lock and app-switcher cover in its own window, above sheets.
struct AppSecurityShieldAnchor: UIViewRepresentable {
    var isPresented: Bool
    var isLocked: Bool
    var stealKeyboard: Bool
    var isAuthenticating: Bool
    var authErrorMessage: String?
    var onUnlock: () -> Void

    func makeUIView(context: Context) -> ShieldAnchorUIView {
        let view = ShieldAnchorUIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.onWindowChange = { [weak coordinator = context.coordinator] in
            coordinator?.apply()
        }
        return view
    }

    func updateUIView(_ uiView: ShieldAnchorUIView, context: Context) {
        context.coordinator.onUnlock = onUnlock
        context.coordinator.anchor = uiView
        context.coordinator.state = Coordinator.ShieldPresentation(
            isPresented: isPresented,
            isLocked: isLocked,
            stealKeyboard: stealKeyboard,
            isAuthenticating: isAuthenticating,
            authErrorMessage: authErrorMessage)
        context.coordinator.apply()
    }

    static func dismantleUIView(_ uiView: ShieldAnchorUIView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        struct ShieldPresentation {
            var isPresented: Bool
            var isLocked: Bool
            var stealKeyboard: Bool
            var isAuthenticating: Bool
            var authErrorMessage: String?
        }

        var onUnlock: () -> Void = {}
        weak var anchor: ShieldAnchorUIView?
        var state: ShieldPresentation?
        private var window: UIWindow?
        private var host: UIHostingController<AppSecurityShieldView>?

        func apply() {
            guard let state, let anchor else { return }
            guard state.isPresented else {
                teardown()
                return
            }
            guard let scene = anchor.window?.windowScene else { return }

            let content = AppSecurityShieldView(
                isLocked: state.isLocked,
                isAuthenticating: state.isAuthenticating,
                authErrorMessage: state.authErrorMessage,
                onUnlock: onUnlock)

            if window?.windowScene !== scene {
                teardown()
            }
            if window == nil {
                let window = UIWindow(windowScene: scene)
                window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.alert.rawValue + 1)
                window.backgroundColor = .clear
                let host = UIHostingController(rootView: content)
                host.view.backgroundColor = .clear
                host.safeAreaRegions = []
                window.rootViewController = host
                self.window = window
                self.host = host
            } else {
                host?.rootView = content
            }
            guard let window else { return }
            window.isHidden = false
            if state.stealKeyboard {
                window.makeKeyAndVisible()
            }
        }

        func teardown() {
            window?.isHidden = true
            window?.rootViewController = nil
            window = nil
            host = nil
        }
    }
}
