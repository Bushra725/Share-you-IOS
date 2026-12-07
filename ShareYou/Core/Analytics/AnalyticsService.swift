import Foundation
import SwiftUI
import FirebaseAnalytics
import FirebaseCrashlytics

/// Firebase Analytics — events/params follow the product analytics sheet.
/// Manual `screen_view` / `screen_exit` only (automatic screen reporting is off in Info.plist).
///
/// Lifecycle notes (Firebase reserved / automatic):
///  - `first_open` — SDK logs on first launch after install
///  - `session_start` — SDK logs when a new session begins after inactivity
///  - `app_update` — SDK logs when the app version changes and relaunches
/// We enable collection + session timeout so those fire; we also detect version/first launch
/// for DebugView-friendly companion logging where reserved names cannot be sent manually.
enum AnalyticsService {
    /// Canonical current screen (`HomeScreen`, …).
    private(set) static var currentScreen = ScreenNames.splash
    private(set) static var previousScreen = "none"
    private(set) static var lastAction = "none"
    private static var screenEnteredAt = Date()
    private static var backgroundAt: Date?
    private static var sessionEngaged = false
    private static var onboardingStartedAt: Date?
    private static var bootstrapped = false
    /// Active feature funnels: feature_category → start time (for `duration_sec`).
    private static var featureStartedAt: [String: Date] = [:]
    private static var featureStepIndex: [String: Int] = [:]

    /// Session gap after which Firebase starts a new session (`session_start`).
    private static let sessionTimeoutSec: TimeInterval = 30 * 60

    /// Canonical feature categories used in the sheet funnel.
    enum FeatureCategory: String {
        case fileTransfer = "file_transfer"
        case groupShare = "group_share"
        case pcShare = "pc_share"
        case converter = "converter"
        case cleaner = "cleaner"
        case safebox = "safebox"
        case player = "player"
        case files = "files"
        case premium = "premium"
        case generalNavigation = "general_navigation"
    }

    enum Event: String {
        case tutorialBegin = "tutorial_begin"
        case onboardingStep = "onboarding_step"
        case tutorialComplete = "tutorial_complete"
        case screenExit = "screen_exit"
        case selectContent = "select_content"
        case featureStart = "feature_start"
        case featureStepProgress = "feature_step_progress"
        case featureComplete = "feature_complete"
        case permissionEvent = "permission_event"
        case customAds = "custom_ads"
        case viewPromotion = "view_promotion"
        case subscriptionEvent = "subscription_event"
        case appError = "app_error"
        case settingsChange = "settings_change"
        case share = "share"
        case rateApp = "rate_app"
        case contactUs = "contact_us"
        case attResult = "att_result"
        case forceUpdateShown = "force_update_shown"
        case deepLinkOpen = "deep_link_open"
        case fileSharedIn = "file_shared_in"
        case appForeground = "app_foreground"
        case appBackground = "app_background"
        case filesSelected = "files_selected"
        case fileLimitHit = "file_limit_hit"
        case permissionResult = "permission_result"
        case qrScanned = "qr_scanned"
        case connectAttempt = "connect_attempt"
        case connectSuccess = "connect_success"
        case connectFailed = "connect_failed"
        case sendStart = "send_start"
        case receiveStart = "receive_start"
        case networkHintShown = "network_hint_shown"
        case groupCreate = "group_create"
        case groupJoin = "group_join"
        case featureUnlock = "feature_unlock"
        case disconnect = "disconnect"
        case fileOpen = "file_open"
        case fileSent = "file_sent"
        case fileReceived = "file_received"
        case transferDone = "transfer_done"
        case transferFailed = "transfer_failed"
        case pcStart = "pc_start"
        case pcUpload = "pc_upload"
        case pcDownload = "pc_download"
        case fileImport = "file_import"
        case fileShare = "file_share"
        case fileDelete = "file_delete"
        case musicPlay = "music_play"
        case videoPlay = "video_play"
        case convertStart = "convert_start"
        case convertDone = "convert_done"
        case convertFailed = "convert_failed"
        case vaultSetup = "vault_setup"
        case vaultUnlock = "vault_unlock"
        case vaultAdd = "vault_add"
        case vaultRestore = "vault_restore"
        case junkClean = "junk_clean"
        case cleanScan = "clean_scan"
        case cleanDelete = "clean_delete"
        case paywallView = "paywall_view"
        case beginCheckout = "begin_checkout"
        case purchase = "purchase"
        case purchaseFailed = "purchase_failed"
        case restorePurchases = "restore_purchases"
        case adShow = "ad_show"
        case adReward = "ad_reward"
        case consentResult = "consent_result"
        case login = "login"
        case signUp = "sign_up"
        case logout = "logout"
        case deleteAccount = "delete_account"
        case notificationOpen = "notification_open_app"
        case notificationPermission = "notification_permission"
        case localNotificationScheduled = "local_notification_scheduled"
        case appNotResponding = "app_not_responding"
    }

    // MARK: - Bootstrap (first_open / session_start / app_update)

    /// Call once after `FirebaseApp.configure()`. Enables automatic lifecycle events.
    static func bootstrapLifecycle() {
        guard !bootstrapped else { return }
        bootstrapped = true
        Analytics.setAnalyticsCollectionEnabled(true)
        // After this much background inactivity, the next engagement starts a new session → `session_start`.
        Analytics.setSessionTimeoutInterval(sessionTimeoutSec)

        let d = UserDefaults.standard
        let verKey = "fa_tracked_app_version"
        let buildKey = "fa_tracked_app_build"
        let openedKey = "fa_has_opened"
        let version = AppConfig.version
        let build = AppConfig.build
        let prevVersion = d.string(forKey: verKey)
        let prevBuild = d.string(forKey: buildKey)
        let hasOpened = d.bool(forKey: openedKey)

        if !hasOpened {
            // Firebase SDK emits reserved `first_open` automatically on first launch.
            // Companion signal for DebugView / FIAM (not a reserved name).
            log("sy_first_open", [
                "app_version": version,
                "app_build": build,
                "platform": "ios"
            ])
            Analytics.setUserProperty("true", forName: "first_open_user")
            d.set(true, forKey: openedKey)
            Log.d("Analytics: first_open path (SDK auto + sy_first_open)")
        } else if prevVersion != version || prevBuild != build {
            // Firebase SDK emits reserved `app_update` when version changes.
            log("sy_app_update", [
                "previous_app_version": prevVersion ?? "unknown",
                "previous_app_build": prevBuild ?? "unknown",
                "app_version": version,
                "app_build": build,
                "platform": "ios"
            ])
            Analytics.setUserProperty(prevVersion ?? "unknown", forName: "previous_app_version")
            Log.d("Analytics: app_update path \(prevVersion ?? "?")→\(version)")
        }

        d.set(version, forKey: verKey)
        d.set(build, forKey: buildKey)
        sessionEngaged = true
        // Fresh process start after cold launch also begins a session; SDK logs `session_start`.
        log("sy_session_start", [
            "trigger": "cold_start",
            "app_version": version,
            "screen_name": currentScreen
        ])
    }

    // MARK: - Logging

    static func log(_ event: Event, _ params: [String: Any] = [:]) {
        log(event.rawValue, params)
    }

    static func log(_ name: String, _ params: [String: Any] = [:]) {
        let clean = sanitizeEventName(name)
        var out: [String: Any] = [:]
        for (k, v) in params {
            let key = String(k.prefix(40))
            switch v {
            case let s as String: out[key] = String(s.prefix(100))
            case let i as Int: out[key] = i
            case let i64 as Int64: out[key] = Int(clamping: i64)
            case let d as Double: out[key] = d
            case let f as Float: out[key] = Double(f)
            case let b as Bool: out[key] = b ? "true" : "false"
            default: out[key] = String(describing: v).prefix(100)
            }
        }
        Analytics.logEvent(clean, parameters: out.isEmpty ? nil : out)
        Task { @MainActor in InAppMessagingService.onAnalyticsEvent(clean) }
    }

    private static func sanitizeEventName(_ raw: String) -> String {
        let n = raw.lowercased()
            .replacingOccurrences(of: "[^a-z0-9_]+", with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        let safe = (n.isEmpty || !(n.first?.isLetter ?? false)) ? "x_\(n)" : n
        return String(safe.prefix(40))
    }

    // MARK: - screen_view / screen_exit

    /// Sheet: `screen_view` with screen_name, screen_class, previous_screen, entry_method, feature_category.
    static func screen(
        _ name: String,
        entryMethod: String = "navigation",
        featureCategory: String? = nil,
        screenClass: String? = nil
    ) {
        let resolved = ScreenNames.resolve(name)
        if resolved == currentScreen { return }
        // Leaving previous screen → screen_exit (navigation).
        if currentScreen != "none", screenEnteredAt.timeIntervalSince1970 > 0 {
            emitScreenExit(exitType: "navigation", lastActionOverride: nil)
        }
        previousScreen = currentScreen
        currentScreen = resolved
        screenEnteredAt = Date()
        let feature = featureCategory ?? ScreenNames.featureCategory(for: resolved)
        let cls = screenClass ?? resolved
        Analytics.logEvent(AnalyticsEventScreenView, parameters: [
            AnalyticsParameterScreenName: resolved,
            AnalyticsParameterScreenClass: cls,
            "previous_screen": previousScreen,
            "entry_method": String(entryMethod.prefix(100)),
            "feature_category": String(feature.prefix(100))
        ])
        Crashlytics.crashlytics().setCustomValue(resolved, forKey: "screen")
        AnrMonitor.shared.currentScreen = resolved
        Log.d("screen_view \(resolved) from \(previousScreen) via \(entryMethod)")
    }

    /// Sheet: `screen_exit` — screen_name, exit_type, time_spent_sec, last_action.
    static func screenExit(exitType: String, lastAction: String? = nil) {
        emitScreenExit(exitType: exitType, lastActionOverride: lastAction)
    }

    private static func emitScreenExit(exitType: String, lastActionOverride: String?) {
        let spent = max(0, Int(Date().timeIntervalSince(screenEnteredAt)))
        let action = lastActionOverride ?? lastAction
        log(.screenExit, [
            "screen_name": currentScreen,
            "exit_type": exitType,
            "time_spent_sec": spent,
            "last_action": action
        ])
        screenEnteredAt = Date()
    }

    static func noteAction(_ action: String) {
        lastAction = String(action.prefix(100))
    }

    // MARK: - select_content / clicks

    /// Sheet `select_content` (+ legacy `ui_click` for existing FIAM / reports).
    static func click(_ button: String, screen: String? = nil, _ extra: [String: Any] = [:]) {
        let screenName = ScreenNames.resolve(screen ?? currentScreen)
        let item = String(button.prefix(40))
        noteAction(item)
        var params: [String: Any] = [
            "content_type": extra["content_type"] as? String ?? "button",
            "item_id": item,
            "screen_name": screenName,
            "feature_category": extra["feature_category"] as? String ?? ScreenNames.featureCategory(for: screenName),
            "selection_value": extra["selection_value"] as? String ?? "none"
        ]
        for (k, v) in extra where params[k] == nil {
            params[k] = v
        }
        log(.selectContent, params)
        // Keep ui_click for existing funnels / FIAM triggers.
        var legacy = extra
        legacy["screen_name"] = screenName
        legacy["button_id"] = item
        log("ui_click", legacy)
    }

    // MARK: - Feature funnel (feature_start → feature_step_progress → feature_complete)

    /// Opening a core tool. Pair with `featureStep` then `featureComplete` in the same flow.
    static func featureStart(
        _ category: FeatureCategory,
        sourceScreen: String? = nil
    ) {
        let cat = category.rawValue
        featureStartedAt[cat] = Date()
        featureStepIndex[cat] = 0
        let rawSource = sourceScreen ?? (previousScreen == "none" ? currentScreen : previousScreen)
        let source = ScreenNames.resolve(rawSource)
        log(.featureStart, [
            "feature_category": cat,
            "source_screen": source
        ])
        Log.d("feature_start \(cat) from \(source)")
    }

    /// Convenience: `select_content` for the tap + `feature_start` for the tool open.
    static func openFeature(
        _ category: FeatureCategory,
        itemId: String,
        sourceScreen: String? = nil,
        contentType: String = "card"
    ) {
        let screen = sourceScreen ?? currentScreen
        click(itemId, screen: screen, [
            "content_type": contentType,
            "feature_category": category.rawValue,
            "selection_value": "none"
        ])
        featureStart(category, sourceScreen: screen)
    }

    /// Milestone inside an open feature (`file_selected`, `processing_started`, …).
    @discardableResult
    static func featureStep(
        _ category: FeatureCategory,
        stepName: String,
        stepNumber: Int? = nil
    ) -> Int {
        let cat = category.rawValue
        let next: Int
        if let stepNumber {
            next = stepNumber
            featureStepIndex[cat] = stepNumber
        } else {
            let current = featureStepIndex[cat] ?? 0
            next = current + 1
            featureStepIndex[cat] = next
        }
        // Ensure a funnel exists even if start was missed.
        if featureStartedAt[cat] == nil { featureStartedAt[cat] = Date() }
        log(.featureStepProgress, [
            "feature_category": cat,
            "step_number": next,
            "step_name": String(stepName.prefix(100))
        ])
        return next
    }

    /// End of a feature run. Clears the active funnel timer for that category.
    static func featureComplete(
        _ category: FeatureCategory,
        status: String,
        errorReason: String = "none",
        itemCount: Int = 0,
        dataSizeMb: Double = 0,
        outputAction: String = "none",
        dataTypes: String = "mixed",
        durationSec: Int? = nil
    ) {
        let cat = category.rawValue
        let duration: Int
        if let durationSec {
            duration = max(0, durationSec)
        } else if let start = featureStartedAt[cat] {
            duration = max(0, Int(Date().timeIntervalSince(start)))
        } else {
            duration = 0
        }
        featureStartedAt[cat] = nil
        featureStepIndex[cat] = nil
        log(.featureComplete, [
            "feature_category": cat,
            "status": status,
            "duration_sec": duration,
            "error_reason": String(errorReason.prefix(100)),
            "data_size_mb": (dataSizeMb * 100).rounded() / 100,
            "output_action": outputAction,
            "data_types": dataTypes,
            "item_count": itemCount
        ])
        Log.d("feature_complete \(cat) status=\(status) \(duration)s")
    }

    static func mb(fromBytes bytes: Int64) -> Double {
        Double(max(0, bytes)) / (1024.0 * 1024.0)
    }

    // MARK: - Onboarding (tutorial_begin / onboarding_step / tutorial_complete)

    static func tutorialBegin(onboardingType: String = "first_launch_intro") {
        onboardingStartedAt = Date()
        log(.tutorialBegin, ["onboarding_type": onboardingType])
    }

    static func onboardingStep(
        stepNumber: Int,
        stepName: String,
        userAction: String,
        timeSpentSec: Int? = nil
    ) {
        var params: [String: Any] = [
            "step_number": stepNumber,
            "step_name": stepName,
            "user_action": userAction
        ]
        if let timeSpentSec { params["time_spent_sec"] = timeSpentSec }
        log(.onboardingStep, params)
        // Screen for this onboarding panel.
        let screen: String
        switch stepNumber {
        case 1: screen = ScreenNames.onboardingWelcome
        case 2: screen = ScreenNames.onboardingNotifications
        default: screen = "OnboardingStep\(stepNumber)Screen"
        }
        if userAction == "viewed" {
            self.screen(screen, entryMethod: stepNumber == 1 ? "cold_launch" : "onboarding_next", featureCategory: "onboarding")
        }
    }

    static func tutorialComplete(completionType: String = "completed_all_steps") {
        let total: Int
        if let start = onboardingStartedAt {
            total = max(0, Int(Date().timeIntervalSince(start)))
        } else {
            total = 0
        }
        onboardingStartedAt = nil
        log(.tutorialComplete, [
            "completion_type": completionType,
            "total_time_sec": total
        ])
    }

    // MARK: - Permission (sheet)

    static func permissionEvent(
        type: String,
        status: String,
        screen: String? = nil,
        featureCategory: String = "general_navigation",
        triggerSource: String = "feature_click",
        requestAttempt: Int = 1,
        popupType: String = "system_dialog"
    ) {
        log(.permissionEvent, [
            "permission_type": type,
            "permission_status": status,
            "screen_name": ScreenNames.resolve(screen ?? currentScreen),
            "feature_category": featureCategory,
            "trigger_source": triggerSource,
            "request_attempt": requestAttempt,
            "popup_type": popupType
        ])
    }

    // MARK: - Ads (sheet custom_ads)

    static func customAds(
        placement: String,
        adStatus: String,
        adFormat: String,
        featureCategory: String = "general_navigation",
        adNetwork: String = "admob",
        errorCode: String = "none"
    ) {
        log(.customAds, [
            "placement": placement,
            "ad_status": adStatus,
            "ad_format": adFormat,
            "screen_name": currentScreen,
            "feature_category": featureCategory,
            "ad_network": adNetwork,
            "error_code": errorCode
        ])
    }

    // MARK: - App lifecycle

    static func foreground() {
        let away = backgroundAt.map { Date().timeIntervalSince($0) } ?? 0
        if let backgroundAt, away > 0 {
            log(.appForeground, ["seconds_away": Int(away)])
            // After inactivity ≥ session timeout, Firebase starts a new session (`session_start`).
            if away >= sessionTimeoutSec {
                log("sy_session_start", [
                    "trigger": "resume_after_inactivity",
                    "seconds_away": Int(away),
                    "screen_name": currentScreen
                ])
                Log.d("Analytics: session_start after \(Int(away))s inactivity")
            }
            _ = backgroundAt
        }
        backgroundAt = nil
        sessionEngaged = true
    }

    static func background() {
        backgroundAt = Date()
        emitScreenExit(exitType: "app_minimized", lastActionOverride: lastAction)
        log(.appBackground, ["screen_name": currentScreen])
    }

    // MARK: - Commerce helpers (existing)

    static func logAdImpression(value: Double, currency: String, format: String, unitID: String) {
        Analytics.logEvent(AnalyticsEventAdImpression, parameters: [
            AnalyticsParameterAdPlatform: "AdMob",
            AnalyticsParameterAdSource: "AdMob",
            AnalyticsParameterAdFormat: format,
            AnalyticsParameterAdUnitName: unitID,
            AnalyticsParameterValue: value,
            AnalyticsParameterCurrency: currency
        ])
    }

    static func logPurchase(productID: String, value: Double, currency: String, transactionID: String) {
        Analytics.logEvent(AnalyticsEventPurchase, parameters: [
            AnalyticsParameterTransactionID: transactionID,
            AnalyticsParameterValue: value,
            AnalyticsParameterCurrency: currency,
            AnalyticsParameterItems: [[
                AnalyticsParameterItemID: productID,
                AnalyticsParameterItemName: productID,
                AnalyticsParameterQuantity: 1
            ]]
        ])
    }

    static func bytes(_ n: Int64) -> Int { Int(min(max(n, 0), Int64(Int.max))) }

    static func setSubscriptionUserProperties(tier: String, isPaying: Bool) {
        Analytics.setUserProperty(tier, forName: "subscription_tier")
        Analytics.setUserProperty(isPaying ? "true" : "false", forName: "is_paying_user")
    }
}

// MARK: - SwiftUI helpers

private struct ScreenTrackModifier: ViewModifier {
    let name: String
    let entryMethod: String
    let featureCategory: String?

    func body(content: Content) -> some View {
        content
            .onAppear {
                AnalyticsService.screen(name, entryMethod: entryMethod, featureCategory: featureCategory)
            }
            // `screen_exit` is emitted when the next `screen_view` replaces this screen,
            // or when the app backgrounds (`app_minimized`).
    }
}

extension View {
    /// Logs sheet `screen_view` on appear and `screen_exit` on disappear.
    func trackScreen(
        _ name: String,
        entryMethod: String = "navigation",
        featureCategory: String? = nil
    ) -> some View {
        modifier(ScreenTrackModifier(name: name, entryMethod: entryMethod, featureCategory: featureCategory))
    }
}
