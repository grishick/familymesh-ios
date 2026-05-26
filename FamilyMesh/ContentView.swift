import SwiftUI

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var app: AppViewModel

    var body: some View {
        Group {
            switch app.phase {
            case .bootstrapping:
                ZStack {
                    LinearGradient(
                        colors: [MessengerTheme.backgroundTop, MessengerTheme.backgroundBottom],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .ignoresSafeArea()
                    ProgressView()
                        .tint(MessengerTheme.accent)
                }
            case .login:
                LoginView()
            case .onboarding:
                OnboardingView()
            case .feralRelaySignup:
                FeralRelaySignupView()
            case .feralPin:
                FeralPinView()
            case .chats:
                MainTabView()
            }
        }
        .fullScreenCover(isPresented: $app.isLiveKitCallScreenPresented) {
            if let controller = app.activeLiveKitCallController {
                LiveKitCallShellView(controller: controller)
                    .environmentObject(app)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: app.phase)
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .active:
                AppNotificationCleaner.clearDeliveredNotificationsAndBadge()
                Task {
                    if ThreatModeSettings.shared.mode == .feral {
                        let unlocked = await MasterKeyStore.shared.isUnlocked
                        if !unlocked { return }
                    }
                    await app.refreshRelayMessengerState()
                }
            case .background:
                // Lock-on-background for feral (plan: drops Master Key from RAM).
                Task { await app.lockFeralIfNeeded() }
            default:
                break
            }
        }
    }
}

/// Root tab container for the signed-in state.
/// Tab 0 = Chats, Tab 1 = Calls, Tab 2 = Settings.
/// The selected tab can be driven programmatically via `app.requestedTab`.
private struct MainTabView: View {
    @EnvironmentObject private var app: AppViewModel
    @State private var selectedTab = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                ChatsHomeView()
            }
            .tabItem { Label("Chats", systemImage: "bubble.left.and.bubble.right.fill") }
            .tag(0)

            CallHistorySheet(asTab: true)
                .tabItem { Label("Calls", systemImage: "phone.fill") }
                .tag(1)

            SettingsSheet(asTab: true)
                .tabItem { Label("Settings", systemImage: "gearshape.fill") }
                .tag(2)
        }
        .tint(MessengerTheme.accent)
        .onChange(of: app.requestedTab) { _, newTab in
            if let t = newTab {
                selectedTab = t
                app.requestedTab = nil
            }
        }
    }
}

#Preview {
    ContentView()
        .environmentObject(AppViewModel())
}
