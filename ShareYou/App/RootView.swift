import SwiftUI

struct RootView: View {
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var prefs: Prefs
    @EnvironmentObject private var ads: AdsManager
    @EnvironmentObject private var remoteConfig: RemoteConfigService
    @EnvironmentObject private var video: VideoController
    /// First-launch branded splash (same ~1.8s hold as Android).
    @State private var introSplash = true
    /// One-time notifications prompt for installs that finished onboarding before that page existed.
    @State private var showNotifPrompt = false

    var body: some View {
        ZStack {
            TabView(selection: Binding(
                get: { router.tab },
                set: { tab in
                    let id: String
                    switch tab {
                    case .home: id = "tab_home"
                    case .files: id = "tab_files"
                    case .player: id = "tab_player"
                    case .tools: id = "tab_tools"
                    case .me: id = "tab_me"
                    }
                    AnalyticsService.click(id, screen: "tab_bar")
                    router.tab = tab
                }
            )) {
                tab(path: $router.homePath) { HomeView() }
                    .tabItem { Label("Home", systemImage: "house.fill") }.tag(AppTab.home)
                tab(path: $router.filesPath) { FilesView() }
                    .tabItem { Label("Files", systemImage: "folder.fill") }.tag(AppTab.files)
                tab(path: $router.playerPath) { PlayerTabView() }
                    .tabItem { Label("Player", systemImage: "play.circle.fill") }.tag(AppTab.player)
                tab(path: $router.toolsPath) { ToolsView() }
                    .tabItem { Label("Tools", systemImage: "square.grid.2x2.fill") }.tag(AppTab.tools)
                tab(path: $router.mePath) { MeView() }
                    .tabItem { Label("Me", systemImage: "person.fill") }.tag(AppTab.me)
            }
            .tint(Brand.cyanInk)

            if let toast = router.toast {
                VStack { Spacer(); ToastView(text: toast) }
                    .animation(.spring(), value: router.toast)
                    .allowsHitTesting(false)
            }
            if introSplash || ads.splash {
                SplashView()
                    .transition(.opacity)
                    .task(id: ads.splash) {
                        if ads.splash { await ads.runColdSplash() }
                    }
            }
            if remoteConfig.updateRequired {
                ForceUpdateView()
            }
        }
        .task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            withAnimation(.easeOut(duration: 0.25)) { introSplash = false }
        }
        .onAppear {
            AnalyticsService.screen(router.tab.analyticsName, entryMethod: "bottom_nav", featureCategory: "general_navigation")
        }
        .onChange(of: router.tab) { tab in
            AnalyticsService.screen(tab.analyticsName, entryMethod: "bottom_nav", featureCategory: "general_navigation")
        }
        .preferredColorScheme(prefs.colorScheme)
        .sheet(isPresented: $router.showPaywall) { PaywallView() }
        .fullScreenCover(item: $video.presented) { _ in VideoPlayerScreen() }
        .fullScreenCover(isPresented: Binding(get: { !prefs.onboarded }, set: { prefs.onboarded = !$0 })) {
            OnboardingView()
        }
        .sheet(isPresented: $showNotifPrompt) {
            NotificationPermissionSheet(isPresented: $showNotifPrompt)
        }
        .task(id: "\(introSplash)-\(ads.splash)-\(prefs.onboarded)") {
            guard prefs.onboarded, !prefs.pushAsked, !introSplash, !ads.splash else { return }
            await PushService.shared.refreshStatus()
            guard PushService.shared.authorization == .notDetermined else { return }
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            showNotifPrompt = true
        }
        .onChange(of: router.homePath.count) { _ in ads.noteAction() }
        .onChange(of: router.filesPath.count) { _ in ads.noteAction() }
        .onChange(of: router.toolsPath.count) { count in
            ads.noteAction()
            // Left Safebox (or any tools push) — always re-lock.
            if count == 0 { Vault.shared.lock() }
        }
        .onChange(of: router.mePath.count) { _ in ads.noteAction() }
        .onChange(of: router.tab) { _ in
            ads.noteAction()
            // Tab switch keeps Tools' NavigationStack alive; force lock so reopen asks again.
            Vault.shared.lock()
        }
    }

    private func tab<Content: View>(path: Binding<NavigationPath>, @ViewBuilder root: () -> Content) -> some View {
        NavigationStack(path: path) {
            root()
                .navigationDestination(for: Route.self) { route in destination(route) }
        }
        .safeAreaInset(edge: .bottom) { MiniPlayerBar() }
    }

    @ViewBuilder
    private func destination(_ route: Route) -> some View {
        Group {
            switch route {
            case .send: SendView()
            case .receive(let group): ReceiveView(group: group)
            case .group: GroupShareView()
            case .connect(let group): ConnectView(group: group)
            case .pc: PcShareView()
            case .history: HistoryView()
            case .settings: SettingsView()
            case .account: AccountView()
            case .about: AboutView()
            case .safebox: SafeboxView()
            case .converter: ConverterView()
            case .clean: CleanView()
            case .category(let c): CategoryFilesView(category: c)
            case .browser(let url): FolderBrowserView(folder: url)
            case .largeFiles: LargeFilesView()
            case .music: PlayerTabView()
            case .videos: CategoryFilesView(category: .videos)
            }
        }
        .onAppear {
            AnalyticsService.screen(route.analyticsName, entryMethod: "navigation")
        }
    }
}

struct ForceUpdateView: View {
    @Environment(\.openURL) private var openURL
    var body: some View {
        ZStack {
            Brand.background.ignoresSafeArea()
            VStack(spacing: 16) {
                BrandIconBox(systemName: "arrow.down.app.fill", size: 72)
                Text("Update required").font(.title2.bold())
                Text("A newer version of \(AppConfig.appName) is needed to keep sharing. It only takes a moment.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
                Button {
                    AnalyticsService.click("update_now", screen: "force_update")
                    if let url = AppConfig.appStoreURL { openURL(url) }
                } label: { Text("Update").frame(maxWidth: .infinity) }
                .buttonStyle(BrandButtonStyle())
            }
            .padding(32)
        }
        .onAppear { AnalyticsService.log(.forceUpdateShown, ["required": 1]) }
        .trackScreen(ScreenNames.forceUpdate, entryMethod: "forced")
    }
}

struct OnboardingView: View {
    @EnvironmentObject private var prefs: Prefs
    @State private var page = 0
    @State private var name = ""
    @State private var askingNotif = false
    @State private var stepStartedAt = Date()
    @State private var didBeginTutorial = false
    @State private var reportedPage = 0

    var body: some View {
        VStack(spacing: 0) {
            TabView(selection: $page) {
                welcomePage.tag(0)
                notificationsPage.tag(1)
            }
            .tabViewStyle(.page(indexDisplayMode: .always))
            .animation(.easeInOut, value: page)
        }
        .interactiveDismissDisabled()
        .onAppear { beginTutorialIfNeeded() }
        .onChange(of: page) { newPage in
            guard newPage != reportedPage else { return }
            markStepTransition(from: reportedPage, to: newPage, userAction: newPage > reportedPage ? "next_clicked" : "swiped")
            reportedPage = newPage
        }
    }

    private var welcomePage: some View {
        ScrollView {
            VStack(spacing: 22) {
                Image("AppLogo").resizable().frame(width: 96, height: 96).clipShape(RoundedRectangle(cornerRadius: 24))
                    .padding(.top, 40).accessibilityHidden(true)
                Text("Welcome to \(AppConfig.appName)").font(.title.bold()).multilineTextAlignment(.center)
                Text("Send photos, videos, music and any file to Android phones, iPhones and computers — fast, and without internet.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 8) {
                    Text("Pick your avatar").font(.headline)
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: 10) {
                        ForEach(0..<Prefs.avatars.count, id: \.self) { i in
                            Button {
                                AnalyticsService.click(
                                    "avatar_select",
                                    screen: ScreenNames.onboardingWelcome,
                                    ["content_type": "chip", "selection_value": "\(i)", "avatar_index": i]
                                )
                                prefs.avatar = i
                            } label: {
                                Text(Prefs.avatars[i]).font(.largeTitle)
                                    .frame(width: 48, height: 48)
                                    .background(Circle().fill(prefs.avatar == i ? Brand.cyan3.opacity(0.3) : Color.clear))
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(prefs.avatar == i ? .isSelected : [])
                        }
                    }
                    Text("Your name on other devices").font(.headline).padding(.top, 8)
                    TextField("Device name", text: $name)
                        .textFieldStyle(.roundedBorder)
                        .onAppear { name = prefs.deviceName }
                }
                VStack(alignment: .leading, spacing: 10) {
                    Label("We only ask for a permission when you use the feature that needs it.", systemImage: "hand.raised.fill")
                    Label("Files go straight from phone to phone. Nothing is uploaded.", systemImage: "lock.fill")
                }
                .font(.footnote).foregroundStyle(.secondary)
                Button {
                    let trimmed = name.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty { prefs.deviceName = String(trimmed.prefix(24)) }
                    AnalyticsService.click("onboarding_continue", screen: ScreenNames.onboardingWelcome)
                    withAnimation { page = 1 }
                } label: { Text("Continue").frame(maxWidth: .infinity) }
                .buttonStyle(BrandButtonStyle())
            }
            .padding(24)
        }
    }

    private var notificationsPage: some View {
        VStack(spacing: 22) {
            Spacer(minLength: 24)
            Image(systemName: "bell.badge.fill")
                .font(.system(size: 56))
                .foregroundStyle(Brand.cyanInk)
                .padding(28)
                .background(Brand.cyan3.opacity(0.2), in: Circle())
            Text("Stay in the loop").font(.title.bold()).multilineTextAlignment(.center)
            Text("Allow notifications so we can show transfer progress, finished shares, and helpful reminders. You can change this anytime in Settings.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
            Spacer()
            Button {
                AnalyticsService.click("notifications_allow", screen: ScreenNames.onboardingNotifications)
                askingNotif = true
                Task {
                    AnalyticsService.permissionEvent(
                        type: "notifications",
                        status: "prompt_shown",
                        screen: ScreenNames.onboardingNotifications,
                        featureCategory: "onboarding",
                        triggerSource: "onboarding_flow",
                        requestAttempt: 1,
                        popupType: "system_dialog"
                    )
                    let granted = await PushService.shared.requestPermission()
                    AnalyticsService.permissionEvent(
                        type: "notifications",
                        status: granted ? "granted" : "denied",
                        screen: ScreenNames.onboardingNotifications,
                        featureCategory: "onboarding",
                        triggerSource: "onboarding_flow",
                        requestAttempt: 1,
                        popupType: "system_dialog"
                    )
                    askingNotif = false
                    finishOnboarding(completionType: "completed_all_steps")
                }
            } label: {
                HStack {
                    if askingNotif { ProgressView().tint(.white) }
                    Text(askingNotif ? "Asking…" : "Allow notifications")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(BrandButtonStyle())
            .disabled(askingNotif)
            Button {
                AnalyticsService.click("notifications_not_now", screen: ScreenNames.onboardingNotifications)
                Prefs.shared.pushAsked = true
                finishOnboarding(completionType: "skipped_early")
            } label: {
                Text("Not now").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(askingNotif)
        }
        .padding(24)
    }

    private func beginTutorialIfNeeded() {
        guard !didBeginTutorial else { return }
        didBeginTutorial = true
        stepStartedAt = Date()
        AnalyticsService.tutorialBegin(onboardingType: "first_launch_intro")
        AnalyticsService.onboardingStep(
            stepNumber: 1,
            stepName: "welcome_profile",
            userAction: "viewed",
            timeSpentSec: 0
        )
    }

    private func markStepTransition(from oldPage: Int, to newPage: Int, userAction: String) {
        let spent = max(0, Int(Date().timeIntervalSince(stepStartedAt)))
        let leavingName = oldPage == 0 ? "welcome_profile" : "notification_permission"
        AnalyticsService.onboardingStep(
            stepNumber: oldPage + 1,
            stepName: leavingName,
            userAction: userAction,
            timeSpentSec: spent
        )
        stepStartedAt = Date()
        let enteringName = newPage == 0 ? "welcome_profile" : "notification_permission"
        AnalyticsService.onboardingStep(
            stepNumber: newPage + 1,
            stepName: enteringName,
            userAction: "viewed",
            timeSpentSec: 0
        )
    }

    private func finishOnboarding(completionType: String) {
        let spent = max(0, Int(Date().timeIntervalSince(stepStartedAt)))
        AnalyticsService.onboardingStep(
            stepNumber: 2,
            stepName: "notification_permission",
            userAction: completionType == "skipped_early" ? "skipped" : "next_clicked",
            timeSpentSec: spent
        )
        AnalyticsService.tutorialComplete(completionType: completionType)
        prefs.onboarded = true
        AdsManager.shared.onOnboardingFinished()
    }
}

/// Allow / Not now sheet for users who already passed the old onboarding.
struct NotificationPermissionSheet: View {
    @Binding var isPresented: Bool
    @State private var asking = false

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "bell.badge.fill")
                .font(.system(size: 44))
                .foregroundStyle(Brand.cyanInk)
                .padding(.top, 12)
            Text("Stay in the loop").font(.title2.bold())
            Text("Allow notifications for transfer progress and reminders. You can change this in Settings anytime.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button {
                AnalyticsService.click("notifications_allow", screen: ScreenNames.notifPrompt)
                asking = true
                Task {
                    AnalyticsService.permissionEvent(
                        type: "notifications",
                        status: "prompt_shown",
                        screen: ScreenNames.notifPrompt,
                        featureCategory: "onboarding",
                        triggerSource: "post_onboarding_prompt"
                    )
                    let granted = await PushService.shared.requestPermission()
                    AnalyticsService.permissionEvent(
                        type: "notifications",
                        status: granted ? "granted" : "denied",
                        screen: ScreenNames.notifPrompt,
                        featureCategory: "onboarding",
                        triggerSource: "post_onboarding_prompt"
                    )
                    asking = false
                    isPresented = false
                }
            } label: {
                HStack {
                    if asking { ProgressView() }
                    Text(asking ? "Asking…" : "Allow notifications").frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(BrandButtonStyle())
            .disabled(asking)
            Button {
                AnalyticsService.click("notifications_not_now", screen: ScreenNames.notifPrompt)
                Prefs.shared.pushAsked = true
                isPresented = false
            } label: {
                Text("Not now").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(asking)
        }
        .padding(24)
        .presentationDetents([.medium])
        .interactiveDismissDisabled(asking)
        .trackScreen(ScreenNames.notifPrompt, entryMethod: "sheet", featureCategory: "onboarding")
    }
}
