import SwiftUI

@main struct SaddleIOSApp: App {
    @State private var model = IOSAppModel()
    @State private var security = IOSSecuritySettings()

    var body: some Scene {
        WindowGroup {
            SaddleIOSRoot()
                .environment(model)
                .environment(security)
        }
    }
}

private struct SaddleIOSRoot: View {
    @Environment(IOSAppModel.self) private var model
    @Environment(IOSSecuritySettings.self) private var security
    @Environment(\.scenePhase) private var scenePhase
    @State private var lock = AppSecurityLockManager()

    private var shouldShowShield: Bool {
        if lock.isLocked { return true }
        guard security.hideScreenInAppSwitcher else { return false }
        return scenePhase != .active
    }

    var body: some View {
        @Bindable var model = model
        ConnectionListView()
            .background {
                AppSecurityShieldAnchor(
                    isPresented: shouldShowShield,
                    isLocked: lock.isLocked,
                    stealKeyboard: lock.isLocked && scenePhase == .active,
                    isAuthenticating: lock.isAuthenticating,
                    authErrorMessage: lock.authErrorMessage,
                    onUnlock: { Task { await lock.authenticate() } }
                )
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
            }
            .sheet(item: Binding(
                get: { model.hostKeyPrompt },
                set: { if $0 == nil { model.respondToHostKey(trusted: false) } }
            )) { prompt in
                HostKeyVerificationSheet(prompt: prompt) { accepted in
                    model.respondToHostKey(trusted: accepted)
                }
            }
            .alert(model.notice?.title ?? "", isPresented: Binding(
                get: { model.notice != nil },
                set: { if !$0 { model.notice = nil } }
            )) {
                if model.notice?.openURL != nil {
                    Button("Show") { Task { await model.openNoticeURL() } }
                }
                Button("OK", role: .cancel) { model.notice = nil }
            } message: {
                Text(model.notice?.message ?? "")
            }
            .onAppear {
                lock.handleAppear(requireLock: security.requireBiometricAppLock)
            }
            .onChange(of: scenePhase) { _, phase in
                lock.handleScenePhaseChange(phase, requireLock: security.requireBiometricAppLock)
                if phase == .active {
                    Task { await model.refreshAll() }
                }
            }
    }
}
