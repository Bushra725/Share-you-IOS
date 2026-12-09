import SwiftUI

/// Builds and owns every long-lived service (simple constructor-based dependency injection).
/// Views receive these through `@EnvironmentObject`; non-view code gets them passed in or uses `.shared`.
@MainActor
final class AppContainer: ObservableObject {
    let prefs = Prefs.shared
    let router = Router.shared
    let history = HistoryStore.shared
    let network = NetworkMonitor.shared
    let remoteConfig = RemoteConfigService.shared
    let auth = AuthService.shared
    let store = StoreService.shared
    let ads = AdsManager.shared
    let transfer = TransferManager.shared
    let pc = PcShare.shared
    let music = MusicController.shared
    let video = VideoController.shared
    let vault = Vault.shared
    let selection = SelectionStore.shared

    private var started = false

    func start() async {
        guard !started else { return }
        started = true
        network.start()
        AppFiles.prepareFolders()
        store.start()
        auth.start()
        ads.startSession()
        // Start ads immediately — do NOT wait on Remote Config (slow/offline RC was
        // blocking MobileAds.start and made every format look "dead").
        async let adsBoot: Void = ads.gatherConsentAndStart()
        async let rcBoot: Void = remoteConfig.fetch()
        _ = await (adsBoot, rcBoot)
        // FIAM after consent/ads init so cards do not race splash.
        InAppMessagingService.onUIReady()
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            AnalyticsService.foreground()
            ads.appBecameActive()
            store.refreshEntitlements()
            if started {
                remoteConfig.refreshOnForeground()
                LocalNotificationService.shared.cancelTransferWarning()
                LocalNotificationService.shared.rescheduleReminders()
                InAppMessagingService.onUIReady()
            }
        case .background:
            AnalyticsService.background()
            ads.appEnteredBackground()
            vault.lock()
            video.appEnteredBackground()
            if transfer.hasActiveWork { LocalNotificationService.shared.appBackgroundedDuringTransfer() }
        default:
            break
        }
    }
}
