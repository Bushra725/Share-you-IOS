import UIKit
import GoogleMobileAds
import UserMessagingPlatform
import AppTrackingTransparency

/// Ad unit ids. The **Debug** scheme (`USE_TEST_ADS`) always uses Google's official demo units.
/// Release reads production ids from xcconfig → Info.plist.
enum AdConfig {
    #if DEBUG || USE_TEST_ADS
    // https://developers.google.com/admob/ios/test-ads — Debug / test build only.
    static var banner: String { "ca-app-pub-3940256099942544/2435281174" }
    static var banner2: String { "ca-app-pub-3940256099942544/2435281174" }
    static var interstitial: String { "ca-app-pub-3940256099942544/4411468910" }
    static var interstitial2: String { "ca-app-pub-3940256099942544/4411468910" }
    static var rewarded: String { "ca-app-pub-3940256099942544/1712485313" }
    static var rewardedInterstitial: String { "ca-app-pub-3940256099942544/5354046379" }
    static var appOpen: String { "ca-app-pub-3940256099942544/5575463023" }
    static var native: String { "ca-app-pub-3940256099942544/3986624511" }
    #else
    // iOS AdMob app ~7637998540 — Banner/Interstitial 1 primary, 2 as fallback.
    static var banner: String { AppConfig.info("SYAdBannerID") }
    static var banner2: String { AppConfig.info("SYAdBannerID2") }
    static var interstitial: String { AppConfig.info("SYAdInterstitialID") }
    static var interstitial2: String { AppConfig.info("SYAdInterstitialID2") }
    static var rewarded: String { AppConfig.info("SYAdRewardedID") }
    static var rewardedInterstitial: String { AppConfig.info("SYAdRewardedInterstitialID") }
    static var appOpen: String { AppConfig.info("SYAdAppOpenID") }
    static var native: String { AppConfig.info("SYAdNativeID") }
    #endif

    /// Placeholder ids ("REPLACE_ME") are never requested.
    static func usable(_ id: String) -> Bool { id.hasPrefix("ca-app-pub-") && id.contains("/") }

    static var usingGoogleTestUnits: Bool {
        #if DEBUG || USE_TEST_ADS
        true
        #else
        false
        #endif
    }
}

/// AdMob with the same rules as the Android app (`Ads.kt`).
@MainActor
final class AdsManager: NSObject, ObservableObject {
    static let shared = AdsManager()

    enum Place: String {
        case transferDone = "transfer_complete"
        case groupDone = "group_share_complete"
        case pcDone = "pc_share_complete"
        case convertDone = "convert_complete"
        case scanCleaned = "clean_complete"
        case cleanExit = "cleaner_exit"
        case fileOpen = "file_open"
        case videoExit = "video_player_exit"
        case audioExit = "music_player_exit"
        case historyExit = "history_exit"
    }

    /// Holds the branded splash while a cold-start app-open ad is given a few seconds to load.
    @Published private(set) var splash = false
    /// Fail-open so session/splash logic is not blocked before UMP returns.
    @Published private(set) var canRequestAds = true
    @Published private(set) var privacyOptionsRequired = false
    /// True after `MobileAds.shared.start` finishes — banners must wait for this.
    @Published private(set) var sdkReady = false

    private var sdkStarted = false
    private var interstitial: InterstitialAd?
    private var rewarded: RewardedAd?
    private var appOpen: AppOpenAd?
    private var loadingInterstitial = false
    private var loadingRewarded = false
    private var loadingAppOpen = false
    private var showingFullScreen = false
    /// When the last full-screen ad was CLOSED. The interstitial cooldown counts from here, so the time
    /// the ad itself was on screen is never part of the cooldown.
    private var lastAdClosedAt: Date?
    /// Seconds from Firebase Remote Config (`interstitial_cooldown_ms` / `_sec`). No in-app value.
    private var cooldown: TimeInterval { RemoteConfigService.shared.interstitialCooldown }
    private var interstitialsShown = 0
    /// From Remote Config `interstitial_session_cap`; 0 = no cap.
    private var sessionCap = 0
    private var presentingFormat: String?
    private var presentingPlacement = "none"
    private var interstitialPlacement = "none"
    private var rewardPlacement = "premium_unlock"
    private var actionsSinceAd = 0
    private var fileOpens = 0
    private var backgroundAt: Date?
    private var pendingInterstitial = false
    private var pendingAppOpen = false
    /// Keeps cold/onboarding app-open alive even if splash ends before the SDK fills.
    private var wantColdAppOpen = false
    private var flushTimer: Timer?
    private var rewardCallback: (() -> Void)?
    private var rewardEarned = false
    /// Minimum background time before a resume app-open (matches Android default 30s).
    private let appOpenMinBackground: TimeInterval = 30

    private var prefs: Prefs { Prefs.shared }

    /// Remote Config `ads_enabled` is respected in every build (Debug too), so console changes can be tested.
    var adsOff: Bool {
        #if DEBUG || USE_TEST_ADS
        // Test-ads build: serve Google demo units unless a real StoreKit purchase is active.
        StoreService.shared.hasPaidPremium || !RemoteConfigService.shared.adsEnabled || !canRequestAds
        #else
        StoreService.shared.isPremium || !RemoteConfigService.shared.adsEnabled || !canRequestAds
        #endif
    }

    /// `interstitial_ads_enabled` and a Firebase cooldown value must both be present.
    private var interstitialAllowedByRC: Bool {
        RemoteConfigService.shared.interstitialEnabled
    }

    private var sessionCapReached: Bool { sessionCap > 0 && interstitialsShown >= sessionCap }

    private func cooldownRemaining() -> TimeInterval {
        guard let lastAdClosedAt else { return 0 }
        return max(0, cooldown - Date().timeIntervalSince(lastAdClosedAt))
    }

    // MARK: - Session & consent

    func startSession() {
        prefs.appSessions += 1
        interstitialsShown = 0
        actionsSinceAd = 0
        fileOpens = 0
        #if DEBUG || USE_TEST_ADS
        if prefs.premiumDebug {
            Log.d("Test ads: clearing premiumDebug so ads can run")
            prefs.premiumDebug = false
            StoreService.shared.refresh()
        }
        #endif
        applyRemoteLimits()
        // IMPORTANT: do not use `adsOff` here — `canRequestAds` / RC may still be settling.
        // Gate only on real Premium so cold app-open is armed every launch after onboarding.
        let premiumBlocks = StoreService.shared.hasPaidPremium
            || (!AdConfig.usingGoogleTestUnits && StoreService.shared.isPremium)
        if prefs.onboarded && !premiumBlocks {
            splash = true
            wantColdAppOpen = true
            pendingAppOpen = true
            Log.d("Cold app-open armed sessions=\(prefs.appSessions)")
        }
    }

    /// After the notification onboarding page finishes — load and present an app-open when ready.
    func onOnboardingFinished() {
        guard !StoreService.shared.hasPaidPremium else { return }
        wantColdAppOpen = true
        pendingAppOpen = true
        warmAdsIfAllowed()
        Task { await presentAppOpenWhenReady(timeout: 8) }
        maybeAskTracking(after: 1.5)
    }

    /// UMP consent first where required, then Mobile Ads SDK. Debug always allows requests.
    func gatherConsentAndStart() async {
        logAdConfigOnce()
        #if DEBUG || USE_TEST_ADS
        canRequestAds = true
        // Kick SDK immediately so test ads load while UMP runs.
        startSDKIfAllowed()
        #endif

        let params = RequestParameters()
        #if DEBUG || USE_TEST_ADS
        let debug = DebugSettings()
        params.debugSettings = debug
        #endif
        var formShown = false
        do {
            try await ConsentInformation.shared.requestConsentInfoUpdate(with: params)
            if let vc = UIHelpers.topViewController() {
                if ConsentInformation.shared.consentStatus == .required {
                    formShown = true
                    AnalyticsService.permissionEvent(type: "ads_consent", status: "prompt_shown",
                                                     featureCategory: "general_navigation",
                                                     triggerSource: "auto_on_launch", popupType: "consent_form")
                }
                try await ConsentForm.loadAndPresentIfRequired(from: vc)
            } else {
                Log.d("Consent: no top VC yet — continuing")
            }
        } catch {
            Log.d("Consent: \(error.localizedDescription)")
        }
        if formShown {
            let obtained = ConsentInformation.shared.consentStatus == .obtained && ConsentInformation.shared.canRequestAds
            AnalyticsService.permissionEvent(type: "ads_consent", status: obtained ? "granted" : "denied",
                                             featureCategory: "general_navigation",
                                             triggerSource: "auto_on_launch", popupType: "consent_form")
        }
        privacyOptionsRequired = ConsentInformation.shared.privacyOptionsRequirementStatus == .required
        #if DEBUG || USE_TEST_ADS
        canRequestAds = true
        #else
        canRequestAds = ConsentInformation.shared.canRequestAds
        if !canRequestAds && !privacyOptionsRequired {
            canRequestAds = true
            Log.d("Consent: fail-open canRequestAds=true")
        }
        #endif
        Log.d("Ads gate premium=\(StoreService.shared.isPremium) paid=\(StoreService.shared.hasPaidPremium) debugPremium=\(prefs.premiumDebug) rcAds=\(RemoteConfigService.shared.adsEnabled) canRequest=\(canRequestAds) adsOff=\(adsOff) sessions=\(prefs.appSessions) splash=\(splash)")
        startSDKIfAllowed()
        if !sdkStarted || !sdkReady {
            Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if !self.canRequestAds { self.canRequestAds = true }
                self.startSDKIfAllowed()
            }
        }
        // ATT comes right after the UMP form (Google's recommended order), once onboarding is done.
        if prefs.onboarded { maybeAskTracking(after: 1) }
    }

    func showPrivacyOptions() async {
        AnalyticsService.permissionEvent(type: "ads_consent", status: "prompt_shown",
                                         triggerSource: "settings_button", popupType: "privacy_options_form")
        do {
            if let vc = UIHelpers.topViewController() {
                try await ConsentForm.presentPrivacyOptionsForm(from: vc)
            }
        } catch {
            Log.d("Privacy options: \(error.localizedDescription)")
        }
        canRequestAds = ConsentInformation.shared.canRequestAds || ConsentInformation.shared.privacyOptionsRequirementStatus != .required
        AnalyticsService.permissionEvent(type: "ads_consent",
                                         status: ConsentInformation.shared.canRequestAds ? "granted" : "denied",
                                         triggerSource: "settings_button", popupType: "privacy_options_form")
        startSDKIfAllowed()
    }

    private func startSDKIfAllowed() {
        guard canRequestAds else {
            splash = false
            Log.d("Ads SDK not started — canRequestAds=false")
            return
        }
        if sdkStarted {
            warmAdsIfAllowed()
            return
        }
        sdkStarted = true
        #if DEBUG || USE_TEST_ADS
        Log.d("MobileAds TEST ADS build — banner/interstitial/rewarded/appOpen/native demo units")
        #endif
        let appId = AppConfig.info("GADApplicationIdentifier")
        Log.d("MobileAds.shared.start() appId=\(appId.isEmpty ? "MISSING" : String(appId.prefix(28)))… testUnits=\(AdConfig.usingGoogleTestUnits)")
        MobileAds.shared.start { [weak self] status in
            Task { @MainActor in
                guard let self else { return }
                self.sdkReady = true
                Log.d("MobileAds ready adapters=\(status.adapterStatusesByClassName.count) adsOff=\(self.adsOff)")
                self.objectWillChange.send()
                self.warmAdsIfAllowed()
            }
        }
    }

    private func warmAdsIfAllowed() {
        guard sdkReady else { return }
        guard !adsOff else {
            splash = false
            wantColdAppOpen = false
            pendingAppOpen = false
            Log.d("Ads suppressed (premium/RC)")
            return
        }
        if splash || wantColdAppOpen { pendingAppOpen = true }
        Task { await self.preloadInterstitialAsync() }
        Task { await self.prepareRewardedAsync() }
        Task { await self.loadAppOpenAsync() }
    }

    private static var didLogAdConfig = false
    private func logAdConfigOnce() {
        guard !Self.didLogAdConfig else { return }
        Self.didLogAdConfig = true
        Log.d("AdConfig testUnits=\(AdConfig.usingGoogleTestUnits) banner=\(AdConfig.usable(AdConfig.banner)) interstitial=\(AdConfig.usable(AdConfig.interstitial)) rewarded=\(AdConfig.usable(AdConfig.rewarded)) appOpen=\(AdConfig.usable(AdConfig.appOpen)) native=\(AdConfig.usable(AdConfig.native))")
        Log.d("AdConfig ids banner=\(AdConfig.banner) banner2=\(AdConfig.banner2) interstitial=\(AdConfig.interstitial) interstitial2=\(AdConfig.interstitial2) appOpen=\(AdConfig.appOpen) native=\(AdConfig.native) rewarded=\(AdConfig.rewarded) rewardedInterstitial=\(AdConfig.rewardedInterstitial)")
    }

    private var askingTracking = false

    /// App Tracking Transparency prompt. Shown once, in the first session after onboarding and the UMP form,
    /// as soon as no splash / full-screen ad / sheet transition is on screen (waits up to 2 minutes).
    /// `attAsked` is stored only after iOS really showed the dialog, so a blocked attempt is retried.
    func maybeAskTracking(after seconds: Double = 1.5) {
        guard !askingTracking, ATTrackingManager.trackingAuthorizationStatus == .notDetermined else { return }
        askingTracking = true
        Task {
            defer { askingTracking = false }
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            let deadline = Date().addingTimeInterval(120)
            while Date() < deadline {
                if UIApplication.shared.applicationState == .active, !showingFullScreen, !splash, prefs.onboarded { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            guard UIApplication.shared.applicationState == .active, !showingFullScreen, !splash,
                  ATTrackingManager.trackingAuthorizationStatus == .notDetermined else { return }
            AnalyticsService.permissionEvent(type: "app_tracking", status: "prompt_shown",
                                             featureCategory: "general_navigation",
                                             triggerSource: "auto_after_consent", popupType: "system_dialog")
            let status = await ATTrackingManager.requestTrackingAuthorization()
            let result: String
            switch status {
            case .authorized: result = "granted"
            case .denied, .restricted: result = "denied"
            default: result = "dismissed"
            }
            if status != .notDetermined { prefs.attAsked = true }
            AnalyticsService.permissionEvent(type: "app_tracking", status: result,
                                             featureCategory: "general_navigation",
                                             triggerSource: "auto_after_consent", popupType: "system_dialog")
        }
    }

    // MARK: - App lifecycle

    func appEnteredBackground() { backgroundAt = Date() }

    func appBecameActive() {
        let away = backgroundAt.map { Date().timeIntervalSince($0) }
        backgroundAt = nil
        if sdkReady && !adsOff { warmAdsIfAllowed() }
        guard let away else { return }
        if away >= appOpenMinBackground && !adsOff {
            Log.d("App-open resume after \(Int(away))s")
            pendingAppOpen = true
            if appOpen != nil {
                showAppOpen(ignoreCooldown: true)
            } else {
                Task { await loadAppOpenAsync() }
            }
        } else {
            flushPending()
        }
    }

    func noteAction() { actionsSinceAd += 1 }

    func markTaskDone() {
        let first = !prefs.firstTaskDone
        prefs.firstTaskDone = true
        if first { maybeAskTracking(after: 2) }
        flushPending()
        if pendingInterstitial { scheduleFlush() }
    }

    // MARK: - Cold-start splash with app-open ad

    func runColdSplash() async {
        guard splash else { return }
        if adsOff {
            splash = false
            wantColdAppOpen = false
            return
        }
        pendingAppOpen = true
        wantColdAppOpen = true
        let wait = Double.random(in: 4...8)
        let start = Date()
        while Date().timeIntervalSince(start) < wait {
            if sdkReady && !adsOff { await loadAppOpenAsync() }
            if appOpen != nil && !blockedNow() && canRequestAds { break }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        splash = false
        if appOpen != nil && !blockedNow() && !adsOff {
            showAppOpen(ignoreCooldown: true)
        } else {
            Log.d("App-open cold splash miss sdkReady=\(sdkReady) loaded=\(appOpen != nil) adsOff=\(adsOff)")
            await loadAppOpenAsync()
            await presentAppOpenWhenReady(timeout: 4)
        }
    }

    private func presentAppOpenWhenReady(timeout: TimeInterval) async {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if adsOff || showingFullScreen { return }
            if sdkReady { await loadAppOpenAsync() }
            if appOpen != nil && !splash && !blockedNow() {
                showAppOpen(ignoreCooldown: true)
                return
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        Log.d("App-open ready-wait timeout pending=\(pendingAppOpen)")
    }

    // MARK: - Interstitials

    func applyRemoteLimits() {
        let rc = RemoteConfigService.shared
        sessionCap = max(0, rc.interstitialSessionCap)
        Log.d("Ads cooldown=\(cooldown)s (after ad close) sessionCap=\(sessionCap) rcSource=\(rc.interstitialCooldownSource) adsEnabled=\(rc.adsEnabled) interstitialEnabled=\(rc.interstitialEnabled)")
        // A new value applies at once: a pending interstitial waits for the new remaining time.
        if pendingInterstitial { scheduleFlush() }
        objectWillChange.send()
        warmAdsIfAllowed()
    }

    #if DEBUG
    func debugInterstitialCooldown() -> (cooldown: TimeInterval, remaining: TimeInterval) {
        (cooldown, cooldownRemaining())
    }

    func debugResetInterstitialCooldown() {
        lastAdClosedAt = nil
        actionsSinceAd = 2
        prefs.firstTaskDone = true
        Log.d("debug: interstitial cooldown reset")
    }

    /// Try an interstitial while still obeying the Firebase cooldown (counts from last ad close).
    /// Returns remaining seconds if still cooling down; queues the ad to show when the timer hits 0.
    @discardableResult
    func debugTryInterstitialRespectingCooldown() -> TimeInterval {
        prefs.firstTaskDone = true
        // Bypass the "2 actions since last ad" gate so CD testing only measures RC cooldown.
        actionsSinceAd = max(actionsSinceAd, 2)
        let left = cooldownRemaining()
        interstitialPlacement = Place.historyExit.rawValue
        pendingInterstitial = true
        if left > 0 {
            Log.d("debug: interstitial queued — RC cooldown \(String(format: "%.1f", left))s left (after ad close)")
            scheduleFlush()
            return left
        }
        showInterstitialNow()
        return 0
    }

    func debugForceInterstitial() {
        debugResetInterstitialCooldown()
        tryShow(.historyExit)
    }

    func debugForceAppOpen() {
        prefs.appSessions = max(prefs.appSessions, 2)
        pendingAppOpen = true
        if appOpen != nil {
            showAppOpen(ignoreCooldown: true)
        } else {
            Task {
                await loadAppOpenAsync()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if self.appOpen != nil { self.showAppOpen(ignoreCooldown: true) }
            }
        }
    }
    #endif

    func tryShow(_ place: Place, count: Int = 1) {
        guard interstitialAllowedByRC else {
            Log.d("Interstitial blocked by Remote Config (enabled=\(RemoteConfigService.shared.interstitialEnabled) source=\(RemoteConfigService.shared.interstitialCooldownSource))")
            return
        }
        actionsSinceAd += 1
        guard placeReady(place, count: count) else { return }
        interstitialPlacement = place.rawValue
        pendingInterstitial = true
        // custom_ads not_ready: the placement was due (all rules passed) but no ad is loaded.
        if !adsOff, gatesOK(), interstitial == nil {
            AnalyticsService.customAds(placement: place.rawValue, adStatus: "not_ready", adFormat: "interstitial",
                                       errorCode: loadErrorCode ?? "not_loaded")
        }
        showInterstitialNow()
    }

    /// Last interstitial load error (e.g. no_fill) for custom_ads.error_code.
    private var loadErrorCode: String?

    private func placeReady(_ place: Place, count: Int) -> Bool {
        let n = max(1, count)
        switch place {
        case .fileOpen:
            let crossed = fileOpens / 4 != (fileOpens + n) / 4
            fileOpens += n
            return crossed
        default:
            return true
        }
    }

    private func gatesOK() -> Bool {
        if adsOff || showingFullScreen || splash { return false }
        if sessionCapReached { return false }
        if interstitialsShown > 0 && actionsSinceAd < 2 { return false }
        #if !DEBUG
        if prefs.appSessions <= 1 && !prefs.firstTaskDone { return false }
        #endif
        if cooldownRemaining() > 0 { return false }
        if blockedNow() { return false }
        return true
    }

    private func showInterstitialNow() {
        guard pendingInterstitial else { return }
        guard interstitialAllowedByRC else { pendingInterstitial = false; return }
        if adsOff || sessionCapReached { pendingInterstitial = false; return }
        guard gatesOK() else {
            Log.d("Interstitial gated sessions=\(prefs.appSessions) firstTask=\(prefs.firstTaskDone) shown=\(interstitialsShown) actions=\(actionsSinceAd)")
            Task { await preloadInterstitialAsync() }
            scheduleFlush()
            return
        }
        guard let ad = interstitial else {
            Log.d("Interstitial not ready — preloading")
            Task { await preloadInterstitialAsync() }
            scheduleFlush()
            return
        }
        interstitial = nil
        pendingInterstitial = false
        pendingAppOpen = false
        wantColdAppOpen = false
        showingFullScreen = true
        presentingFormat = "interstitial"
        presentingPlacement = interstitialPlacement
        interstitialsShown += 1
        actionsSinceAd = 0
        ad.fullScreenContentDelegate = self
        AnalyticsService.customAds(placement: interstitialPlacement, adStatus: "shown", adFormat: "interstitial")
        Log.d("Interstitial presenting")
        // Google SwiftUI samples present with nil root; falls back to key window.
        ad.present(from: UIHelpers.topViewController())
        Task { await preloadInterstitialAsync() }
    }

    private func preloadInterstitialAsync() async {
        guard sdkReady, !adsOff, interstitial == nil, !loadingInterstitial, AdConfig.usable(AdConfig.interstitial) else { return }
        loadingInterstitial = true
        let units = [AdConfig.interstitial, AdConfig.interstitial2]
            .filter { AdConfig.usable($0) }
            .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        for (index, unit) in units.enumerated() {
            Log.d("Interstitial loading unit=\(unit) attempt=\(index + 1)/\(units.count)")
            do {
                let ad = try await InterstitialAd.load(with: unit, request: Request())
                Self.attachPaidTracking(ad, unitID: unit, format: "interstitial")
                interstitial = ad
                loadErrorCode = nil
                Log.d("Interstitial loaded unit=\(unit)")
                flushPending()
                loadingInterstitial = false
                return
            } catch {
                Log.d("Interstitial failed unit=\(unit): \(error.localizedDescription)")
                loadErrorCode = (error as NSError).code == 1 ? "no_fill" : "load_error_\((error as NSError).code)"
            }
        }
        loadingInterstitial = false
    }

    // MARK: - Pending flush

    private func blockedNow() -> Bool {
        TransferManager.shared.hasActiveWork || MusicController.shared.isPlaying || VideoController.shared.isPlaying
            || PcShare.shared.running
    }

    private func scheduleFlush() {
        let delay: TimeInterval
        if blockedNow() { delay = 2 }
        else if cooldownRemaining() > 0 {
            // Wake exactly when the Firebase cooldown (counted from the last ad close) runs out.
            delay = cooldownRemaining() + 0.25
        } else { delay = 1.5 }
        flushTimer?.invalidate()
        let t = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.adsOff { self.pendingInterstitial = false; self.pendingAppOpen = false; return }
                self.flushPending()
                if self.pendingInterstitial || self.pendingAppOpen { self.scheduleFlush() }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        flushTimer = t
    }

    private func flushPending() {
        guard !adsOff, !showingFullScreen, !splash, UIApplication.shared.applicationState == .active else { return }
        if pendingAppOpen && appOpen != nil && !blockedNow() {
            showAppOpen(ignoreCooldown: true)
            return
        }
        if pendingInterstitial && !blockedNow() { showInterstitialNow() }
    }

    // MARK: - App open

    private func loadAppOpenAsync() async {
        guard sdkReady, !adsOff, appOpen == nil, !loadingAppOpen, AdConfig.usable(AdConfig.appOpen) else {
            Log.d("App-open skip load sdkReady=\(sdkReady) adsOff=\(adsOff) loading=\(loadingAppOpen) usable=\(AdConfig.usable(AdConfig.appOpen))")
            return
        }
        loadingAppOpen = true
        Log.d("App-open loading unit=\(AdConfig.appOpen)")
        do {
            let ad = try await AppOpenAd.load(with: AdConfig.appOpen, request: Request())
            Self.attachPaidTracking(ad, unitID: AdConfig.appOpen, format: "app_open")
            appOpen = ad
            Log.d("App-open loaded pending=\(pendingAppOpen) splash=\(splash)")
            if (pendingAppOpen || wantColdAppOpen) && !splash {
                flushPending()
            }
        } catch {
            Log.d("App-open failed: \(error.localizedDescription)")
            Task {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if self.wantColdAppOpen || self.pendingAppOpen { await self.loadAppOpenAsync() }
            }
        }
        loadingAppOpen = false
    }

    private func showAppOpen(ignoreCooldown: Bool) {
        guard !adsOff else { return }
        if splash {
            pendingAppOpen = true
            wantColdAppOpen = true
            return
        }
        if showingFullScreen || blockedNow() {
            pendingAppOpen = true
            scheduleFlush()
            return
        }
        guard let ad = appOpen else {
            pendingAppOpen = true
            Task { await loadAppOpenAsync() }
            return
        }
        if !ignoreCooldown, cooldownRemaining() > 0 {
            pendingAppOpen = true
            scheduleFlush()
            return
        }
        appOpen = nil
        pendingAppOpen = false
        wantColdAppOpen = false
        showingFullScreen = true
        presentingFormat = "app_open"
        presentingPlacement = backgroundAt == nil && interstitialsShown == 0 && lastAdClosedAt == nil ? "app_launch" : "app_resume"
        ad.fullScreenContentDelegate = self
        AnalyticsService.customAds(placement: presentingPlacement, adStatus: "shown", adFormat: "app_open",
                                   featureCategory: "general_navigation")
        Log.d("App-open presenting")
        ad.present(from: UIHelpers.topViewController())
    }

    // MARK: - Rewarded

    private func prepareRewardedAsync() async {
        guard sdkReady, rewarded == nil, !loadingRewarded, AdConfig.usable(AdConfig.rewarded) else { return }
        loadingRewarded = true
        Log.d("Rewarded loading unit=\(AdConfig.rewarded)")
        do {
            let ad = try await RewardedAd.load(with: AdConfig.rewarded, request: Request())
            Self.attachPaidTracking(ad, unitID: AdConfig.rewarded, format: "rewarded")
            rewarded = ad
            Log.d("Rewarded loaded")
        } catch {
            Log.d("Rewarded failed: \(error.localizedDescription)")
        }
        loadingRewarded = false
    }

    func prepareRewarded() {
        Task { await prepareRewardedAsync() }
    }

    /// Plays a rewarded ad. `onReward` only runs after the viewer has earned the reward.
    func showRewarded(
        placement: String = "premium_unlock",
        onReward: @escaping () -> Void,
        onUnavailable: @escaping (String) -> Void
    ) {
        guard canRequestAds else {
            onUnavailable(String(localized: "Ads are turned off by your privacy choices. Get Premium to unlock everything."))
            return
        }
        guard NetworkMonitor.shared.isOnline else {
            onUnavailable(String(localized: "The reward video needs internet. Connect to Wi-Fi or mobile data, then try again."))
            return
        }
        guard let ad = rewarded else {
            AnalyticsService.customAds(placement: placement, adStatus: "not_ready", adFormat: "rewarded",
                                       errorCode: "not_loaded")
            Task { await prepareRewardedAsync() }
            onUnavailable(String(localized: "The reward video is not ready yet. Stay on a network with internet and try again."))
            return
        }
        rewarded = nil
        rewardEarned = false
        rewardCallback = onReward
        showingFullScreen = true
        presentingFormat = "rewarded"
        presentingPlacement = placement
        rewardPlacement = placement
        ad.fullScreenContentDelegate = self
        AnalyticsService.customAds(placement: placement, adStatus: "shown", adFormat: "rewarded",
                                   featureCategory: "premium")
        ad.present(from: UIHelpers.topViewController()) { [weak self] in
            Task { @MainActor in self?.rewardEarned = true }
        }
    }

    fileprivate func fullScreenDismissed() {
        showingFullScreen = false
        // Cooldown starts NOW (ad closed), not when it was presented.
        lastAdClosedAt = Date()
        presentingFormat = nil
        if rewardEarned, let cb = rewardCallback {
            AnalyticsService.customAds(placement: rewardPlacement, adStatus: "reward_earned", adFormat: "rewarded",
                                       featureCategory: "premium")
            cb()
        }
        rewardEarned = false
        rewardCallback = nil
        Task { await preloadInterstitialAsync() }
        Task { await prepareRewardedAsync() }
        Task { await loadAppOpenAsync() }
        flushPending()
    }

    // MARK: - Adjust ad revenue

    static func trackPaidImpression(_ value: AdValue, unitID: String, format: String) {
        let micros = value.value.multiplying(byPowerOf10: 6).int64Value
        AdjustService.trackAdRevenue(
            valueMicros: micros,
            currency: value.currencyCode,
            adUnitID: unitID,
            format: format
        )
        // GA4 gets `ad_impression` (with value) automatically from the AdMob ↔ Firebase link.
    }

    private static func attachPaidTracking(_ ad: InterstitialAd, unitID: String, format: String) {
        ad.paidEventHandler = { trackPaidImpression($0, unitID: unitID, format: format) }
    }

    private static func attachPaidTracking(_ ad: AppOpenAd, unitID: String, format: String) {
        ad.paidEventHandler = { trackPaidImpression($0, unitID: unitID, format: format) }
    }

    private static func attachPaidTracking(_ ad: RewardedAd, unitID: String, format: String) {
        ad.paidEventHandler = { trackPaidImpression($0, unitID: unitID, format: format) }
    }
}

extension AdsManager: FullScreenContentDelegate {
    nonisolated func adDidDismissFullScreenContent(_ ad: FullScreenPresentingAd) {
        Task { @MainActor in self.fullScreenDismissed() }
    }

    nonisolated func ad(_ ad: FullScreenPresentingAd, didFailToPresentFullScreenContentWithError error: Error) {
        Task { @MainActor in
            Log.d("Fullscreen present failed: \(error.localizedDescription)")
            AnalyticsService.customAds(placement: self.presentingPlacement, adStatus: "failed_to_show",
                                       adFormat: self.presentingFormat ?? "unknown",
                                       errorCode: "present_error_\((error as NSError).code)")
            if self.presentingFormat == "interstitial" { self.interstitialsShown = max(0, self.interstitialsShown - 1) }
            self.presentingFormat = nil
            self.showingFullScreen = false
            self.rewardCallback = nil
            Task { await self.preloadInterstitialAsync() }
            Task { await self.prepareRewardedAsync() }
            Task { await self.loadAppOpenAsync() }
        }
    }
}
