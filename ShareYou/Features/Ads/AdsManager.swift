import UIKit
import GoogleMobileAds
import UserMessagingPlatform
import AppTrackingTransparency

/// Ad unit ids. Debug always uses Google's official demo units so every format fills.
/// Release reads production ids from xcconfig → Info.plist.
enum AdConfig {
    #if DEBUG
    // https://developers.google.com/admob/ios/test-ads
    static var banner: String { "ca-app-pub-3940256099942544/2435281174" }
    static var interstitial: String { "ca-app-pub-3940256099942544/4411468910" }
    static var rewarded: String { "ca-app-pub-3940256099942544/1712485313" }
    static var appOpen: String { "ca-app-pub-3940256099942544/5575463023" }
    static var native: String { "ca-app-pub-3940256099942544/3986624511" }
    #else
    static var banner: String { AppConfig.info("SYAdBannerID") }
    static var interstitial: String { AppConfig.info("SYAdInterstitialID") }
    static var rewarded: String { AppConfig.info("SYAdRewardedID") }
    static var appOpen: String { AppConfig.info("SYAdAppOpenID") }
    static var native: String { AppConfig.info("SYAdNativeID") }
    #endif

    /// Placeholder ids ("REPLACE_ME") are never requested.
    static func usable(_ id: String) -> Bool { id.hasPrefix("ca-app-pub-") && id.contains("/") }

    static var usingGoogleTestUnits: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }
}

/// AdMob with the same rules as the Android app (`Ads.kt`):
///  - UMP consent (GDPR) is gathered before any ad request; ATT is asked after consent, later, at a calm moment.
///  - Interstitials: never on app start; only after the first finished task in session 1; 60–90 s cooldown;
///    4–6 per session; at least 2 user actions between two; never during a transfer or while audio/video plays.
///  - App-open ad: cold start after onboarding (3–5 s splash wait), or when returning after 30+ seconds.
///  - Rewarded: unlocks a feature until midnight, or Premium for 24 h.
///  - Premium hides every ad.
@MainActor
final class AdsManager: NSObject, ObservableObject {
    static let shared = AdsManager()

    enum Place {
        case transferDone, groupDone, pcDone, convertDone, scanCleaned, cleanExit
        case fileOpen, videoExit, audioExit, historyExit
    }

    /// Holds the branded splash while a cold-start app-open ad is given a few seconds to load.
    @Published private(set) var splash = false
    @Published private(set) var canRequestAds = false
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
    private var lastShown: Date?
    private var cooldown: TimeInterval = 75
    private var interstitialsShown = 0
    private var sessionCap = 3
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

    var adsOff: Bool {
        #if DEBUG
        // Debug builds always serve Google test ads — ignore Remote Config kill-switch and
        // debug-Premium toggle so QA can verify every format. Real StoreKit Premium still hides ads.
        if StoreService.shared.hasPaidPremium { return true }
        return !canRequestAds
        #else
        StoreService.shared.isPremium || !RemoteConfigService.shared.adsEnabled || !canRequestAds
        #endif
    }

    // MARK: - Session & consent

    func startSession() {
        prefs.appSessions += 1
        interstitialsShown = 0
        actionsSinceAd = 0
        fileOpens = 0
        #if DEBUG
        // Clear accidental debug-Premium so test ads are not silently suppressed.
        if prefs.premiumDebug {
            Log.d("Debug: clearing premiumDebug so test ads can run")
            prefs.premiumDebug = false
            StoreService.shared.refresh()
        }
        #endif
        applyRemoteLimits()
        // Cold-start app-open: every launch after onboarding when not Premium.
        if prefs.onboarded && !adsOff {
            splash = true
            wantColdAppOpen = true
            pendingAppOpen = true
        }
    }

    /// After the notification onboarding page finishes — load and present an app-open when ready.
    func onOnboardingFinished() {
        guard !adsOff else { return }
        wantColdAppOpen = true
        pendingAppOpen = true
        warmAdsIfAllowed()
        Task { await presentAppOpenWhenReady(timeout: 8) }
    }

    /// UMP consent first (shows Google's form only where required, e.g. EEA/UK), then the Mobile Ads SDK.
    func gatherConsentAndStart() async {
        logAdConfigOnce()
        let params = RequestParameters()
        #if DEBUG
        let debug = DebugSettings()
        // Uncomment to test the GDPR form outside the EEA:
        // debug.geography = .EEA
        params.debugSettings = debug
        #endif
        do {
            try await ConsentInformation.shared.requestConsentInfoUpdate(with: params)
            if let vc = UIHelpers.topViewController() {
                try await ConsentForm.loadAndPresentIfRequired(from: vc)
            } else {
                Log.d("Consent: no top VC yet — continuing")
            }
        } catch {
            Log.d("Consent: \(error.localizedDescription)")
        }
        privacyOptionsRequired = ConsentInformation.shared.privacyOptionsRequirementStatus == .required
        #if DEBUG
        // Debug builds always request ads (Google test units) so banners/app-open are verifiable.
        canRequestAds = true
        #else
        canRequestAds = ConsentInformation.shared.canRequestAds
        // Fail open outside regions that require a consent form.
        if !canRequestAds && !privacyOptionsRequired {
            canRequestAds = true
            Log.d("Consent: fail-open canRequestAds=true")
        }
        #endif
        AnalyticsService.log(.consentResult, ["can_request_ads": canRequestAds ? 1 : 0])
        Log.d("Ads gate premium=\(StoreService.shared.isPremium) debugPremium=\(prefs.premiumDebug) rcAds=\(RemoteConfigService.shared.adsEnabled) canRequest=\(canRequestAds) adsOff=\(adsOff) sessions=\(prefs.appSessions)")
        startSDKIfAllowed()
        // Retry if start was skipped (rare race before UI / consent settles).
        if !sdkStarted || !sdkReady {
            Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if !self.canRequestAds { self.canRequestAds = true }
                self.startSDKIfAllowed()
            }
        }
        if prefs.appSessions >= 2 { maybeAskTracking(after: 2) }
    }

    /// Settings › Privacy choices (required by UMP when `privacyOptionsRequired`).
    func showPrivacyOptions() async {
        do {
            if let vc = UIHelpers.topViewController() {
                try await ConsentForm.presentPrivacyOptionsForm(from: vc)
            }
        } catch {
            Log.d("Privacy options: \(error.localizedDescription)")
        }
        canRequestAds = ConsentInformation.shared.canRequestAds || ConsentInformation.shared.privacyOptionsRequirementStatus != .required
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
        #if DEBUG
        // Demo units already return test creatives; keep logging explicit for QA.
        Log.d("MobileAds DEBUG using Google TEST units banner/interstitial/rewarded/appOpen/native")
        #endif
        let appId = AppConfig.info("GADApplicationIdentifier")
        Log.d("MobileAds.shared.start() appId=\(appId.isEmpty ? "MISSING" : String(appId.prefix(28)))… testUnits=\(AdConfig.usingGoogleTestUnits)")
        // Must wait for init — loading banners/app-open before this often fails silently.
        MobileAds.shared.start { [weak self] status in
            Task { @MainActor in
                guard let self else { return }
                self.sdkReady = true
                Log.d("MobileAds ready adapters=\(status.adapterStatusesByClassName.count) adsOff=\(self.adsOff)")
                self.warmAdsIfAllowed()
            }
        }
    }

    /// Preload fullscreen inventory once the SDK is ready and ads are allowed.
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
        preloadInterstitial()
        prepareRewarded()
        loadAppOpen()
    }

    private static var didLogAdConfig = false
    private func logAdConfigOnce() {
        guard !Self.didLogAdConfig else { return }
        Self.didLogAdConfig = true
        Log.d("AdConfig testUnits=\(AdConfig.usingGoogleTestUnits) banner=\(AdConfig.usable(AdConfig.banner)) interstitial=\(AdConfig.usable(AdConfig.interstitial)) rewarded=\(AdConfig.usable(AdConfig.rewarded)) appOpen=\(AdConfig.usable(AdConfig.appOpen)) native=\(AdConfig.usable(AdConfig.native))")
        Log.d("AdConfig ids banner=\(AdConfig.banner) interstitial=\(AdConfig.interstitial) appOpen=\(AdConfig.appOpen) native=\(AdConfig.native) rewarded=\(AdConfig.rewarded)")
    }

    /// App Tracking Transparency, asked once, after consent, never on the first screen of the first launch.
    func maybeAskTracking(after seconds: Double = 1.5) {
        guard !prefs.attAsked, ATTrackingManager.trackingAuthorizationStatus == .notDetermined else { return }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard UIApplication.shared.applicationState == .active, !showingFullScreen, !splash else { return }
            prefs.attAsked = true
            let status = await ATTrackingManager.requestTrackingAuthorization()
            let name: String
            switch status {
            case .authorized: name = "authorized"
            case .denied: name = "denied"
            case .restricted: name = "restricted"
            case .notDetermined: name = "not_determined"
            @unknown default: name = "unknown"
            }
            AnalyticsService.log(.attResult, ["status": name])
        }
    }

    // MARK: - App lifecycle

    func appEnteredBackground() { backgroundAt = Date() }

    func appBecameActive() {
        defer { backgroundAt = nil }
        // Premium may have expired while backgrounded — refresh ad gates.
        if sdkReady && !adsOff { warmAdsIfAllowed() }
        guard let away = backgroundAt.map({ Date().timeIntervalSince($0) }) else { return }
        if away >= appOpenMinBackground && !adsOff {
            Log.d("App-open resume after \(Int(away))s")
            pendingAppOpen = true
            if appOpen != nil { showAppOpen(ignoreCooldown: true) } else { loadAppOpen() }
        } else {
            flushPending()
        }
    }

    /// A navigation counts as a user action. Two are required between interstitials.
    func noteAction() { actionsSinceAd += 1 }

    /// The first finished task of session 1 is what allows interstitials to start.
    func markTaskDone() {
        let first = !prefs.firstTaskDone
        prefs.firstTaskDone = true
        if first { maybeAskTracking(after: 3) }
        // First-session gate may have been holding a pending interstitial.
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
        // Wait for consent/SDK + fill (up to ~8s) — banner-ready alone is not enough for fullscreen.
        let wait = Double.random(in: 4...8)
        let start = Date()
        while Date().timeIntervalSince(start) < wait {
            if sdkReady && !adsOff { loadAppOpen() }
            if appOpen != nil && !blockedNow() && canRequestAds { break }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        splash = false
        if appOpen != nil && !blockedNow() && !adsOff {
            showAppOpen(ignoreCooldown: true)
        } else {
            Log.d("App-open cold splash miss sdkReady=\(sdkReady) loaded=\(appOpen != nil) adsOff=\(adsOff)")
            loadAppOpen()
            await presentAppOpenWhenReady(timeout: 4)
        }
    }

    /// Poll until an app-open is loaded (or timeout), then present.
    private func presentAppOpenWhenReady(timeout: TimeInterval) async {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if adsOff || showingFullScreen { return }
            if sdkReady { loadAppOpen() }
            if appOpen != nil && !splash && !blockedNow() {
                showAppOpen(ignoreCooldown: true)
                return
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        Log.d("App-open ready-wait timeout pending=\(pendingAppOpen)")
    }

    // MARK: - Interstitials

    /// Picks up a new cooldown or session cap after Remote Config activates.
    /// Cooldown may be `0` when Firebase sets `interstitial_cooldown_ms` to 0.
    func applyRemoteLimits() {
        let rc = RemoteConfigService.shared
        sessionCap = rc.interstitialSessionCap > 0 ? rc.interstitialSessionCap : Int.random(in: 2...3)
        cooldown = max(0, rc.interstitialCooldown)
        Log.d("Ads cooldown=\(Int(cooldown * 1000))ms sessionCap=\(sessionCap) rcSource=\(rc.interstitialCooldownSource) adsEnabled=\(rc.adsEnabled)")
        // Refresh views that gate on computed `adsOff`, then warm inventory.
        objectWillChange.send()
        warmAdsIfAllowed()
    }

    #if DEBUG
    /// `(cooldownSec, remainingSec)` for the Home debug CD chip.
    func debugInterstitialCooldown() -> (cooldown: TimeInterval, remaining: TimeInterval) {
        let left: TimeInterval
        if let lastShown {
            left = max(0, cooldown - Date().timeIntervalSince(lastShown))
        } else {
            left = 0
        }
        return (cooldown, left)
    }

    func debugResetInterstitialCooldown() {
        lastShown = nil
        actionsSinceAd = 2
        prefs.firstTaskDone = true
        Log.d("debug: interstitial cooldown reset")
    }

    /// Try interstitial while respecting cooldown. Returns remaining seconds if blocked.
    @discardableResult
    func debugTryInterstitialRespectingCooldown() -> TimeInterval {
        prefs.firstTaskDone = true
        let left = debugInterstitialCooldown().remaining
        if left > 0 { return left }
        tryShow(.historyExit)
        return 0
    }

    func debugForceInterstitial() {
        debugResetInterstitialCooldown()
        tryShow(.historyExit)
    }

    /// Home debug chip: force an app-open attempt.
    func debugForceAppOpen() {
        prefs.appSessions = max(prefs.appSessions, 2)
        pendingAppOpen = true
        if appOpen != nil {
            showAppOpen(ignoreCooldown: true)
        } else {
            loadAppOpen()
            Task {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if self.appOpen != nil { self.showAppOpen(ignoreCooldown: true) }
            }
        }
    }
    #endif

    func tryShow(_ place: Place, count: Int = 1) {
        guard RemoteConfigService.shared.interstitialEnabled else { return }
        // Match Android: a finished place counts as a user action for the min-actions gap.
        actionsSinceAd += 1
        guard placeReady(place, count: count) else { return }
        pendingInterstitial = true
        showInterstitialNow()
    }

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
        if interstitialsShown >= sessionCap { return false }
        if interstitialsShown > 0 && actionsSinceAd < 2 { return false }
        // Release: first session waits for a finished task. Debug: allow immediately (Android parity).
        #if !DEBUG
        if prefs.appSessions <= 1 && !prefs.firstTaskDone { return false }
        #endif
        if let lastShown, Date().timeIntervalSince(lastShown) < cooldown { return false }
        if blockedNow() { return false }
        return true
    }

    private func showInterstitialNow() {
        guard pendingInterstitial else { return }
        guard RemoteConfigService.shared.interstitialEnabled else { pendingInterstitial = false; return }
        if adsOff || interstitialsShown >= sessionCap { pendingInterstitial = false; return }
        guard gatesOK() else {
            Log.d("Interstitial gated sessions=\(prefs.appSessions) firstTask=\(prefs.firstTaskDone) shown=\(interstitialsShown) actions=\(actionsSinceAd)")
            preloadInterstitial()
            scheduleFlush()
            return
        }
        guard let ad = interstitial, let vc = UIHelpers.topViewController() else {
            Log.d("Interstitial not ready loaded=\(interstitial != nil) — preloading")
            preloadInterstitial()
            scheduleFlush()
            return
        }
        interstitial = nil
        pendingInterstitial = false
        pendingAppOpen = false
        wantColdAppOpen = false
        showingFullScreen = true
        lastShown = Date()
        interstitialsShown += 1
        actionsSinceAd = 0
        ad.fullScreenContentDelegate = self
        AnalyticsService.log(.adShow, ["ad_format": "interstitial", "placement": "fullscreen"])
        Log.d("Interstitial presenting")
        ad.present(from: vc)
        // Reload inventory after show without resetting sessionCap mid-flight.
        preloadInterstitial()
    }

    private func preloadInterstitial() {
        guard sdkReady, !adsOff, interstitial == nil, !loadingInterstitial, AdConfig.usable(AdConfig.interstitial) else { return }
        loadingInterstitial = true
        InterstitialAd.load(with: AdConfig.interstitial, request: Request()) { [weak self] ad, error in
            Task { @MainActor in
                guard let self else { return }
                self.loadingInterstitial = false
                if let ad {
                    Self.attachPaidTracking(ad, unitID: AdConfig.interstitial, format: "interstitial")
                    self.interstitial = ad
                    self.flushPending()
                } else { Log.d("Interstitial failed: \(error?.localizedDescription ?? "")") }
            }
        }
    }

    // MARK: - Pending flush

    /// No full-screen ad during a transfer or while audio or video is playing.
    private func blockedNow() -> Bool {
        TransferManager.shared.hasActiveWork || MusicController.shared.isPlaying || VideoController.shared.isPlaying
            || PcShare.shared.running
    }

    private func scheduleFlush() {
        let delay: TimeInterval
        if blockedNow() { delay = 2 }
        else if let lastShown, Date().timeIntervalSince(lastShown) < cooldown {
            delay = min(90, cooldown - Date().timeIntervalSince(lastShown) + 0.25)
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

    private func loadAppOpen() {
        guard sdkReady, !adsOff, appOpen == nil, !loadingAppOpen, AdConfig.usable(AdConfig.appOpen) else {
            Log.d("App-open skip load sdkReady=\(sdkReady) adsOff=\(adsOff) loading=\(loadingAppOpen) usable=\(AdConfig.usable(AdConfig.appOpen))")
            return
        }
        loadingAppOpen = true
        Log.d("App-open loading unit=\(AdConfig.appOpen.prefix(28))…")
        AppOpenAd.load(with: AdConfig.appOpen, request: Request()) { [weak self] ad, error in
            Task { @MainActor in
                guard let self else { return }
                self.loadingAppOpen = false
                if let ad {
                    Self.attachPaidTracking(ad, unitID: AdConfig.appOpen, format: "app_open")
                    self.appOpen = ad
                    Log.d("App-open loaded pending=\(self.pendingAppOpen) splash=\(self.splash)")
                    if (self.pendingAppOpen || self.wantColdAppOpen) && !self.splash {
                        self.flushPending()
                    }
                } else {
                    Log.d("App-open failed: \(error?.localizedDescription ?? "unknown")")
                    // Retry once after a short delay — first request often races SDK start.
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        if self.wantColdAppOpen || self.pendingAppOpen { self.loadAppOpen() }
                    }
                }
            }
        }
    }

    private func showAppOpen(ignoreCooldown: Bool) {
        guard !adsOff else { return }
        // During branded splash we only queue — present right after splash clears.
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
        guard let ad = appOpen, let vc = UIHelpers.topViewController() else {
            pendingAppOpen = true
            loadAppOpen()
            return
        }
        if !ignoreCooldown, let lastShown, Date().timeIntervalSince(lastShown) < cooldown {
            pendingAppOpen = true
            scheduleFlush()
            return
        }
        appOpen = nil
        pendingAppOpen = false
        wantColdAppOpen = false
        showingFullScreen = true
        lastShown = Date()
        ad.fullScreenContentDelegate = self
        AnalyticsService.log(.adShow, ["ad_format": "app_open", "placement": "splash"])
        Log.d("App-open presenting")
        ad.present(from: vc)
    }

    // MARK: - Rewarded

    func prepareRewarded() {
        guard sdkReady, rewarded == nil, !loadingRewarded, AdConfig.usable(AdConfig.rewarded) else { return }
        loadingRewarded = true
        RewardedAd.load(with: AdConfig.rewarded, request: Request()) { [weak self] ad, error in
            Task { @MainActor in
                guard let self else { return }
                self.loadingRewarded = false
                if let ad {
                    Self.attachPaidTracking(ad, unitID: AdConfig.rewarded, format: "rewarded")
                }
                self.rewarded = ad
                if ad == nil { Log.d("Rewarded failed: \(error?.localizedDescription ?? "")") }
            }
        }
    }

    /// Plays a rewarded ad. `onReward` only runs after the viewer has earned the reward.
    func showRewarded(onReward: @escaping () -> Void, onUnavailable: @escaping (String) -> Void) {
        guard canRequestAds else {
            onUnavailable(String(localized: "Ads are turned off by your privacy choices. Get Premium to unlock everything."))
            return
        }
        guard NetworkMonitor.shared.isOnline else {
            onUnavailable(String(localized: "The reward video needs internet. Connect to Wi-Fi or mobile data, then try again."))
            return
        }
        guard let ad = rewarded, let vc = UIHelpers.topViewController() else {
            prepareRewarded()
            onUnavailable(String(localized: "The reward video is not ready yet. Stay on a network with internet and try again."))
            return
        }
        rewarded = nil
        rewardEarned = false
        rewardCallback = onReward
        showingFullScreen = true
        ad.fullScreenContentDelegate = self
        AnalyticsService.log(.adShow, ["ad_format": "rewarded", "placement": "premium_unlock"])
        ad.present(from: vc) { [weak self] in
            Task { @MainActor in self?.rewardEarned = true }
        }
    }

    fileprivate func fullScreenDismissed() {
        showingFullScreen = false
        if rewardEarned, let cb = rewardCallback {
            AnalyticsService.log(.adReward)
            cb()
        }
        rewardEarned = false
        rewardCallback = nil
        preloadInterstitial()
        prepareRewarded()
        loadAppOpen()
        flushPending()
    }

    // MARK: - Adjust ad revenue

    /// Shared by fullscreen ads + banner/native in `AdViews`.
    static func trackPaidImpression(_ value: AdValue, unitID: String, format: String) {
        let micros = value.value.multiplying(byPowerOf10: 6).int64Value
        AdjustService.trackAdRevenue(
            valueMicros: micros,
            currency: value.currencyCode,
            adUnitID: unitID,
            format: format
        )
        AnalyticsService.logAdImpression(
            value: value.value.doubleValue,
            currency: value.currencyCode,
            format: format,
            unitID: unitID
        )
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
            self.showingFullScreen = false
            self.rewardCallback = nil
            self.preloadInterstitial()
            self.prepareRewarded()
            self.loadAppOpen()
        }
    }
}
