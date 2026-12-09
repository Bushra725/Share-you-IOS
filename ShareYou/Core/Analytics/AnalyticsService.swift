import Foundation
import SwiftUI
import Network
import FirebaseAnalytics
import FirebaseCrashlytics

/// Firebase Analytics — the ONLY event names this app sends are the ones in the event sheet
/// ("Event fixes" › Sheet1). Every other name is translated into a sheet event or dropped here,
/// so feature code can never add an idle or duplicate event by accident.
///
/// Sheet events: screen_view, screen_exit, select_content, feature_start, feature_step_progress,
/// feature_complete, permission_event, custom_ads, tutorial_begin, onboarding_step, tutorial_complete,
/// view_promotion, begin_checkout, purchase, subscription_event, app_error.
/// User properties: subscription_tier, is_paying_user.
///
/// Automatic Firebase events stay automatic (never logged by hand, so never duplicated):
/// first_open, session_start, app_update, user_engagement, in_app_purchase, notification_* (FCM),
/// ad_impression (AdMob linked to Firebase).
///
/// Ordering rules enforced here:
///  - Home is not reported until the splash and onboarding are gone (`openGate`), so a cold start reads
///    splash → onboarding → home, never home → splash.
///  - Every screen_view (after the first) is preceded by the screen_exit of the screen being left.
///    exit_type: navigation, back_pressed, tab_switch, app_minimized, task_abandoned.
///  - feature_start fires once per run; a step or a complete that arrives without a start emits the start first.
///    A repeated identical step is not logged twice. feature_complete closes the run.
///  - Leaving a tool (converter, cleaner, safebox, files, account) for another area closes its open run
///    with status = cancelled (error_reason = user_exit) and that screen's exit_type = task_abandoned.
enum AnalyticsService {
    static let sheetEvents: Set<String> = [
        "screen_view", "screen_exit", "select_content",
        "feature_start", "feature_step_progress", "feature_complete",
        "permission_event", "custom_ads",
        "tutorial_begin", "onboarding_step", "tutorial_complete",
        "view_promotion", "begin_checkout", "purchase", "subscription_event",
        "app_error"
    ]

    // MARK: - State (main thread)

    private(set) static var currentScreen = ScreenNames.splash
    private(set) static var previousScreen = "none"
    private(set) static var lastAction = "none"
    private static var previousAction = "none"
    private static var screenEnteredAt = Date()
    private static var hasViewedScreen = false
    private static var stack: [String] = []
    private static var pendingEntry: String?
    private static var tabSwitchUntil: Date?
    private static var gateOpen = false
    private static var deferredScreen: (name: String, entry: String, category: String?)?
    private static var onboardingStartedAt: Date?
    private static var bootstrapped = false

    private struct Funnel {
        var startedAt: Date
        var step: Int
        var lastStep: String
    }
    private static var funnels: [String: Funnel] = [:]
    /// Tools that only run while their screens are open. Leaving them cancels the run.
    private static let foregroundFeatures: Set<String> = ["converter", "cleaner", "safebox", "files", "account"]
    /// Tools that can keep working after their screens close (a transfer or PC server in progress).
    /// Leaving them cancels the run only when no session is live.
    private static let sessionFeatures: Set<String> = ["file_transfer", "group_share", "pc_share"]
    private static var liveFeatures = Set<String>()

    /// TransferManager / PcShare report a live session so leaving the screen does not cancel the run.
    static func setLive(_ category: FeatureCategory, _ live: Bool) {
        if live { liveFeatures.insert(category.rawValue) } else { liveFeatures.remove(category.rawValue) }
    }

    /// Receive / connect / progress screens are shared by 1-to-1 and group sharing.
    private static func sameFamily(_ a: String, _ b: String) -> Bool {
        let transfer: Set<String> = ["file_transfer", "group_share"]
        return a == b || (transfer.contains(a) && transfer.contains(b))
    }

    private static func isAbandoned(_ running: String, leavingFor category: String) -> Bool {
        if sameFamily(running, category) { return false }
        if foregroundFeatures.contains(running) { return true }
        return sessionFeatures.contains(running) && !liveFeatures.contains(running)
    }

    /// Screens shown on top of a tool. Opening them never abandons the tool's run.
    private static let overlayScreens: Set<String> = [
        ScreenNames.filePreview, ScreenNames.premium, ScreenNames.notifPrompt
    ]

    /// Session gap after which Firebase starts a new session (`session_start`, automatic).
    private static let sessionTimeoutSec: TimeInterval = 30 * 60

    enum FeatureCategory: String {
        case fileTransfer = "file_transfer"
        case groupShare = "group_share"
        case pcShare = "pc_share"
        case converter = "converter"
        case cleaner = "cleaner"
        case safebox = "safebox"
        case player = "player"
        case files = "files"
        case account = "account"
        case premium = "premium"
        case generalNavigation = "general_navigation"
    }

    /// Legacy names still used by feature code. They are NOT sent as-is: `translate` maps each one
    /// to a sheet event (or drops it when the same call site already logs the sheet event).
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

    // MARK: - Bootstrap

    /// Call once after `FirebaseApp.configure()`. Lifecycle events (first_open, session_start,
    /// app_update) are logged automatically by the SDK — never manually, so they are never duplicated.
    static func bootstrapLifecycle() {
        guard !bootstrapped else { return }
        bootstrapped = true
        Analytics.setAnalyticsCollectionEnabled(true)
        Analytics.setSessionTimeoutInterval(sessionTimeoutSec)
        NetStatus.shared.start()
    }

    // MARK: - Sending

    /// The single exit point to Firebase. Names outside the sheet are refused.
    private static func emit(_ name: String, _ params: [String: Any]) {
        guard sheetEvents.contains(name) else {
            Log.d("Analytics: dropped non-sheet event \(name)")
            return
        }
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
            case let arr as [[String: Any]]: out[key] = arr
            default: out[key] = String(String(describing: v).prefix(100))
            }
        }
        Analytics.logEvent(name, parameters: out)
        Log.d("📊 \(name) \(out)")
    }

    /// Kept for existing call sites: a raw name is sent only if it is a sheet event.
    static func log(_ name: String, _ params: [String: Any] = [:]) {
        if let event = Event(rawValue: name) { log(event, params) } else { emit(name, params) }
    }

    /// Legacy event → sheet event translation. See the table in README › Analytics.
    static func log(_ event: Event, _ params: [String: Any] = [:]) {
        switch event {
        // Sheet events passed straight through.
        case .tutorialBegin, .onboardingStep, .tutorialComplete, .screenExit, .selectContent,
             .featureStart, .featureStepProgress, .featureComplete, .permissionEvent, .customAds,
             .subscriptionEvent, .appError:
            emit(event.rawValue, params)
        case .viewPromotion:
            emit("view_promotion", [
                "promotion_name": params["promotion_name"] as? String ?? "pro_paywall_v1",
                "creative_slot": params["creative_slot"] as? String ?? "app"
            ])
            Task { @MainActor in
                InAppMessagingService.trigger("paywall_view")
                InAppMessagingService.trigger("paywall_viewed")
            }
        case .beginCheckout:
            let item = params["item_id"] as? String ?? params["items"] as? String ?? "unknown"
            beginCheckout(itemID: item,
                          value: params["value"] as? Double ?? 0,
                          currency: params["currency"] as? String ?? "USD")
        case .purchase:
            break // logged by logPurchase with the transaction id

        // Already covered by a select_content / feature event at the same call site.
        case .settingsChange, .share, .rateApp, .contactUs, .forceUpdateShown, .appForeground, .appBackground,
             .filesSelected, .fileLimitHit, .sendStart, .fileSent, .fileReceived, .transferDone, .pcStart,
             .pcUpload, .pcDownload, .fileOpen, .convertStart, .convertDone, .vaultAdd, .vaultRestore,
             .cleanScan, .cleanDelete, .paywallView, .adShow, .adReward, .featureUnlock, .logout,
             .deleteAccount, .notificationPermission, .localNotificationScheduled:
            break

        // Entry method of the next screen_view.
        case .deepLinkOpen:
            pendingEntry = "deep_link"
        case .fileSharedIn:
            pendingEntry = "share_sheet"
        case .notificationOpen:
            let local = (params["source"] as? String) == "local"
            pendingEntry = local ? "local_notification" : "push_notification"
            if local {
                // FCM pushes are reported automatically (notification_open); local ones are not.
                click("local_notification", screen: currentScreen, [
                    "content_type": "notification",
                    "selection_value": params["route"] as? String ?? "none"
                ])
            }

        // Permissions.
        case .permissionResult:
            let granted = (params["granted"] as? Int ?? 0) == 1
            permissionEvent(type: params["permission"] as? String ?? "camera",
                            status: granted ? "granted" : "denied")
        case .consentResult:
            let ok = (params["can_request_ads"] as? Int ?? 0) == 1
            permissionEvent(type: "ads_consent", status: ok ? "granted" : "denied",
                            triggerSource: "auto_on_launch", popupType: "consent_form")
        case .attResult:
            let s = params["status"] as? String ?? "unknown"
            let status = s == "authorized" ? "granted" : (s == "not_determined" ? "prompt_shown" : "denied")
            permissionEvent(type: "app_tracking", status: status, popupType: "system_dialog")

        // Transfer funnel.
        case .qrScanned:
            if (params["valid"] as? Int ?? 0) == 1 {
                featureStep(activeTransferCategory, stepName: "qr_scanned")
            } else {
                appError(category: "qr_error", code: "ERR_QR_INVALID", message: "not_a_share_you_qr",
                         feature: activeTransferCategory.rawValue, isFatal: false)
            }
        case .connectAttempt:
            featureStep(activeTransferCategory, stepName: "connecting")
        case .connectSuccess:
            featureStep(activeTransferCategory, stepName: "connected")
        case .connectFailed:
            let reason = params["reason"] as? String ?? "unreachable"
            appError(category: "network_error", code: "ERR_CONNECT_FAILED", message: reason,
                     feature: activeTransferCategory.rawValue, isFatal: true)
            featureComplete(activeTransferCategory, status: "failed", errorReason: "connection_failed")
        case .receiveStart:
            featureStep(.fileTransfer, stepName: "receiver_ready")
        case .groupCreate:
            featureStep(.groupShare, stepName: "group_created")
        case .groupJoin:
            featureStep(.groupShare, stepName: "group_joined")
        case .networkHintShown:
            appError(category: "network_error", code: "ERR_NO_WIFI", message: "no_wifi_address",
                     feature: activeTransferCategory.rawValue, isFatal: false)
        case .transferFailed:
            appError(category: "file_transfer_error", code: "ERR_TRANSFER_FAILED",
                     message: params["reason"] as? String ?? "interrupted",
                     feature: activeTransferCategory.rawValue, isFatal: false)
        case .disconnect:
            featureCancelIfActive(.fileTransfer, reason: "user_disconnected")
            featureCancelIfActive(.groupShare, reason: "user_disconnected")

        // Files.
        case .fileImport:
            featureComplete(.files, status: "success", itemCount: params["count"] as? Int ?? 1,
                            outputAction: "imported", dataTypes: "mixed")
        case .fileShare:
            featureComplete(.files, status: "success", itemCount: 1, outputAction: "shared_external",
                            dataTypes: dataTypes(forCategory: params["category"] as? String))
        case .fileDelete:
            featureComplete(.files, status: "success", itemCount: params["count"] as? Int ?? 1,
                            outputAction: "deleted", dataTypes: "mixed")

        // Player.
        case .musicPlay:
            featureStart(.player)
            featureStep(.player, stepName: "music_playback_started")
        case .videoPlay:
            featureStart(.player)
            featureStep(.player, stepName: "video_playback_started")

        // Converter / Safebox / Cleaner.
        case .convertFailed:
            appError(category: "conversion_error", code: "ERR_CONVERT",
                     message: params["reason"] as? String ?? "unknown", feature: "converter", isFatal: false)
        case .vaultSetup:
            featureStep(.safebox, stepName: "vault_created")
        case .vaultUnlock:
            featureStep(.safebox, stepName: "vault_unlocked_\(params["method"] as? String ?? "pin")")
        case .junkClean:
            let bytes = params["bytes"] as? Int ?? 0
            featureComplete(.cleaner, status: "success", dataSizeMb: mb(fromBytes: Int64(bytes)),
                            outputAction: "junk_cleaned", dataTypes: "cache")

        // Subscriptions.
        case .purchaseFailed:
            let reason = params["reason"] as? String ?? "unknown"
            let plan = params["product_id"] as? String ?? "unknown"
            let cancelled = reason == "cancelled"
            subscriptionEvent(status: cancelled ? "checkout_cancelled" : "payment_failed", planId: plan,
                              billingErrorCode: cancelled ? "user_canceled" : sanitize(reason))
            if !cancelled {
                appError(category: "billing_error", code: "ERR_PURCHASE", message: reason,
                         feature: "premium", isFatal: false)
            }
        case .restorePurchases:
            subscriptionEvent(status: (params["found"] as? Int ?? 0) == 1 ? "restored" : "restore_not_found",
                              planId: params["product_id"] as? String ?? "none")

        // Account.
        case .login, .signUp:
            featureComplete(.account, status: "success",
                            outputAction: "\(event == .signUp ? "sign_up" : "login")_\(params["method"] as? String ?? "unknown")",
                            dataTypes: "account")

        // Stability.
        case .appNotResponding:
            appError(category: "anr", code: "ERR_MAIN_THREAD_BLOCKED",
                     message: "blocked_\(params["duration_sec"] as? Int ?? 0)s", isFatal: false)
        }
    }

    // MARK: - screen_view / screen_exit

    private static func isBlocking(_ screen: String) -> Bool {
        screen == ScreenNames.splash || screen == ScreenNames.forceUpdate || screen.hasPrefix("Onboarding")
    }

    /// Opens the screen gate once the splash and onboarding are gone and logs the deferred screen
    /// (normally Home) — so a cold start reads splash → home, never home → splash.
    static func openGate(entryMethod: String = "cold_launch") {
        guard !gateOpen else { return }
        gateOpen = true
        if let d = deferredScreen {
            deferredScreen = nil
            screen(d.name, entryMethod: entryMethod, featureCategory: d.category)
        }
    }

    /// Next screen_view is a bottom-tab switch (called by the tab bar before it changes tab).
    static func beginTabSwitch() {
        tabSwitchUntil = Date().addingTimeInterval(1.0)
    }

    /// Sheet: `screen_view` (screen_name, screen_class, previous_screen, entry_method, feature_category).
    static func screen(
        _ name: String,
        entryMethod: String = "navigation",
        featureCategory: String? = nil,
        screenClass: String? = nil
    ) {
        let resolved = ScreenNames.resolve(name)
        if !gateOpen && !isBlocking(resolved) {
            deferredScreen = (resolved, entryMethod, featureCategory)
            return
        }
        if hasViewedScreen && resolved == currentScreen { return }

        var exitType = "navigation"
        var entry = pendingEntry ?? entryMethod
        pendingEntry = nil
        if let until = tabSwitchUntil, until > Date() {
            tabSwitchUntil = nil
            exitType = "tab_switch"
            entry = "bottom_nav"
            stack = []
        } else if let idx = stack.lastIndex(of: resolved) {
            exitType = "back_pressed"
            entry = "back_button"
            stack.removeSubrange((idx + 1)...)
        }

        let isOverlay = overlayScreens.contains(resolved)
        // An overlay (file preview, paywall, prompt) belongs to the tool it was opened from.
        var category = featureCategory
            ?? (resolved == ScreenNames.filePreview ? ScreenNames.featureCategory(for: currentScreen) : nil)
            ?? ScreenNames.featureCategory(for: resolved)
        // Shared transfer screens report the group category while a group run is open.
        if category == FeatureCategory.fileTransfer.rawValue && funnels[FeatureCategory.groupShare.rawValue] != nil {
            category = FeatureCategory.groupShare.rawValue
        }
        let abandoned: [String] = isOverlay
            ? []
            : funnels.keys.filter { isAbandoned($0, leavingFor: category) }
        if hasViewedScreen {
            emitExit(exitType: abandoned.isEmpty ? exitType : "task_abandoned")
        }
        for cat in abandoned.sorted() {
            if let fc = FeatureCategory(rawValue: cat) {
                featureComplete(fc, status: "cancelled", errorReason: "user_exit")
            }
        }

        if stack.last != resolved { stack.append(resolved) }
        if stack.count > 30 { stack.removeFirst(stack.count - 30) }
        previousScreen = hasViewedScreen ? currentScreen : "none"
        currentScreen = resolved
        emitView(resolved, entry: entry, category: category, screenClass: screenClass)
    }

    private static func emitView(_ screen: String, entry: String, category: String, screenClass: String?) {
        hasViewedScreen = true
        screenEnteredAt = Date()
        lastAction = "none"
        emit("screen_view", [
            AnalyticsParameterScreenName: screen,
            AnalyticsParameterScreenClass: screenClass ?? ScreenNames.screenClass(for: screen),
            "previous_screen": previousScreen,
            "entry_method": entry,
            "feature_category": category
        ])
        Crashlytics.crashlytics().setCustomValue(screen, forKey: "screen")
        AnrMonitor.shared.currentScreen = screen
    }

    /// Sheet: `screen_exit` (screen_name, exit_type, time_spent_sec, last_action).
    static func screenExit(exitType: String, lastAction: String? = nil) {
        guard hasViewedScreen else { return }
        if let lastAction { self.lastAction = lastAction }
        emitExit(exitType: exitType)
    }

    private static func emitExit(exitType: String) {
        emit("screen_exit", [
            "screen_name": currentScreen,
            "exit_type": exitType,
            "time_spent_sec": max(0, Int(Date().timeIntervalSince(screenEnteredAt))),
            "last_action": lastAction
        ])
    }

    /// A tracked screen went away. If nothing else took its place (a sheet or cover was closed, which
    /// does not re-trigger onAppear underneath), report the screen below it again with entry back_button.
    static func screenDisappeared(_ name: String) {
        let resolved = ScreenNames.resolve(name)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard gateOpen, currentScreen == resolved, stack.count >= 2 else { return }
            screen(stack[stack.count - 2], entryMethod: "back_button")
        }
    }

    static func noteAction(_ action: String) {
        previousAction = lastAction == "none" ? previousAction : lastAction
        lastAction = String(action.prefix(100))
    }

    // MARK: - select_content

    /// Sheet `select_content`: content_type, item_id, screen_name, feature_category, selection_value.
    static func click(_ button: String, screen: String? = nil, _ extra: [String: Any] = [:]) {
        let raw = screen ?? currentScreen
        // Bars that float over the current screen report that screen.
        let screenName = ["tab_bar", "mini_player"].contains(raw) ? currentScreen : ScreenNames.resolve(raw)
        let item = String(button.prefix(40))
        noteAction(item)
        emit("select_content", [
            "content_type": extra["content_type"] as? String ?? contentType(for: item, raw: raw, extra: extra),
            "item_id": item,
            "screen_name": screenName,
            "feature_category": extra["feature_category"] as? String ?? ScreenNames.featureCategory(for: screenName),
            "selection_value": selectionValue(extra)
        ])
    }

    private static func contentType(for item: String, raw: String, extra: [String: Any]) -> String {
        if raw == "tab_bar" || item.hasPrefix("tab_") { return "bottom_tab" }
        if raw == "mini_player" { return "mini_player" }
        if extra["on"] != nil || item.hasSuffix("_toggle") { return "toggle" }
        if item.hasPrefix("filter") || item == "section" || item.hasSuffix("_select") { return "chip" }
        if item.hasPrefix("tool_") || item.hasPrefix("category_") || item.hasSuffix("_card") { return "card" }
        return "button"
    }

    /// New state or chosen option; "none" for a plain button.
    private static func selectionValue(_ extra: [String: Any]) -> String {
        if let v = extra["selection_value"] { return "\(v)" }
        if let on = extra["on"] as? Int { return on == 1 ? "on" : "off" }
        for key in ["value", "op", "category", "section", "source", "state", "product_id"] {
            if let v = extra[key] { return "\(v)" }
        }
        if let success = extra["success"] as? Int { return success == 1 ? "success" : "failed" }
        if let count = extra["count"] { return "\(count)" }
        return "none"
    }

    // MARK: - Feature funnel (feature_start → feature_step_progress → feature_complete)

    /// Opening a tool. Only the first call of a run logs; repeats are ignored (no duplicate starts).
    static func featureStart(_ category: FeatureCategory, sourceScreen: String? = nil) {
        let cat = category.rawValue
        guard funnels[cat] == nil else { return }
        let source = ScreenNames.resolve(sourceScreen ?? currentScreen)
        funnels[cat] = Funnel(startedAt: Date(), step: 0, lastStep: "")
        emit("feature_start", ["feature_category": cat, "source_screen": source])
    }

    /// Card / button that opens a tool: select_content, then feature_start.
    static func openFeature(
        _ category: FeatureCategory,
        itemId: String,
        sourceScreen: String? = nil,
        contentType: String = "card"
    ) {
        let screen = sourceScreen ?? currentScreen
        // A run left open from an earlier visit (e.g. files picked, then Back) is closed before the new one.
        if category != .player { featureCancelIfActive(category, reason: "restarted") }
        if category == .groupShare { featureCancelIfActive(.fileTransfer, reason: "restarted") }
        if category == .fileTransfer { featureCancelIfActive(.groupShare, reason: "restarted") }
        click(itemId, screen: screen, [
            "content_type": contentType,
            "feature_category": category.rawValue,
            "selection_value": "none"
        ])
        featureStart(category, sourceScreen: screen)
        let resolved = ScreenNames.resolve(screen)
        pendingEntry = resolved == ScreenNames.home ? "home_card" : (resolved == ScreenNames.tools ? "tools_card" : "card")
    }

    /// Milestone inside a run. Starts the run first if needed; the same step twice in a row logs once.
    @discardableResult
    static func featureStep(_ category: FeatureCategory, stepName: String, stepNumber: Int? = nil) -> Int {
        let cat = category.rawValue
        if funnels[cat] == nil { featureStart(category) }
        guard var f = funnels[cat] else { return 0 }
        let name = String(stepName.prefix(100))
        if f.lastStep == name { return f.step }
        f.step = max(f.step + 1, stepNumber ?? 0)
        f.lastStep = name
        funnels[cat] = f
        emit("feature_step_progress", [
            "feature_category": cat,
            "step_number": f.step,
            "step_name": name
        ])
        return f.step
    }

    /// End of a run (success / failed / cancelled). Starts the run first if needed, then closes it.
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
        if funnels[cat] == nil { featureStart(category) }
        let started = funnels[cat]?.startedAt ?? Date()
        funnels[cat] = nil
        emit("feature_complete", [
            "feature_category": cat,
            "status": status,
            "duration_sec": max(0, durationSec ?? Int(Date().timeIntervalSince(started))),
            "error_reason": sanitize(errorReason),
            "data_size_mb": (max(0, dataSizeMb) * 100).rounded() / 100,
            "output_action": outputAction,
            "data_types": dataTypes,
            "item_count": max(0, itemCount)
        ])
        if status == "success", category == .fileTransfer || category == .groupShare {
            Task { @MainActor in InAppMessagingService.trigger("transfer_done") }
        }
    }

    /// Closes a run only if one is open (never creates start/complete out of nothing).
    static func featureCancelIfActive(_ category: FeatureCategory, reason: String) {
        guard funnels[category.rawValue] != nil else { return }
        featureComplete(category, status: "cancelled", errorReason: reason)
    }

    static func isFeatureActive(_ category: FeatureCategory) -> Bool { funnels[category.rawValue] != nil }

    /// The transfer run in progress (group share when a group run is open).
    static var activeTransferCategory: FeatureCategory {
        funnels[FeatureCategory.groupShare.rawValue] != nil ? .groupShare : .fileTransfer
    }

    static func mb(fromBytes bytes: Int64) -> Double {
        Double(max(0, bytes)) / (1024.0 * 1024.0)
    }

    /// data_types value from file categories: photos_videos, music, documents, apps, mixed…
    static func dataTypes(forCategories cats: [String]) -> String {
        let set = Set(cats.map { $0.lowercased() })
        if set.isEmpty { return "none" }
        if set.isSubset(of: ["photos", "videos", "image", "video"]) { return "photos_videos" }
        if set.count == 1, let one = set.first { return dataTypes(forCategory: one) }
        return "mixed"
    }

    static func dataTypes(forCategory cat: String?) -> String {
        switch cat?.lowercased() ?? "" {
        case "photos", "videos", "image", "video": return "photos_videos"
        case "music", "audio": return "music"
        case "documents", "text", "application": return "documents"
        case "apps": return "apps"
        case "": return "mixed"
        default: return "other"
        }
    }

    // MARK: - Onboarding

    static func tutorialBegin(onboardingType: String = "first_launch_intro") {
        guard onboardingStartedAt == nil else { return }
        onboardingStartedAt = Date()
        emit("tutorial_begin", ["onboarding_type": onboardingType])
    }

    static func onboardingStep(stepNumber: Int, stepName: String, userAction: String, timeSpentSec: Int? = nil) {
        // The panel's screen_view comes first, then the step.
        if userAction == "viewed" {
            let screen = stepNumber == 1 ? ScreenNames.onboardingWelcome : ScreenNames.onboardingNotifications
            self.screen(screen, entryMethod: stepNumber == 1 ? "cold_launch" : "onboarding_next", featureCategory: "onboarding")
        }
        emit("onboarding_step", [
            "step_number": stepNumber,
            "step_name": stepName,
            "user_action": userAction,
            "time_spent_sec": max(0, timeSpentSec ?? 0)
        ])
    }

    static func tutorialComplete(completionType: String = "completed_all_steps") {
        let total = onboardingStartedAt.map { max(0, Int(Date().timeIntervalSince($0))) } ?? 0
        onboardingStartedAt = nil
        emit("tutorial_complete", ["completion_type": completionType, "total_time_sec": total])
    }

    // MARK: - permission_event

    /// Sheet `permission_event`. request_attempt is counted per permission type (1 = first ask).
    static func permissionEvent(
        type: String,
        status: String,
        screen: String? = nil,
        featureCategory: String? = nil,
        triggerSource: String = "feature_click",
        requestAttempt: Int? = nil,
        popupType: String = "system_dialog"
    ) {
        let key = "perm_attempts_\(type)"
        var attempts = UserDefaults.standard.integer(forKey: key)
        if status == "prompt_shown" {
            attempts += 1
            UserDefaults.standard.set(attempts, forKey: key)
        }
        let screenName = ScreenNames.resolve(screen ?? currentScreen)
        emit("permission_event", [
            "permission_type": type,
            "permission_status": status,
            "screen_name": screenName,
            "feature_category": featureCategory ?? ScreenNames.featureCategory(for: screenName),
            "trigger_source": triggerSource,
            "request_attempt": requestAttempt ?? max(1, attempts),
            "popup_type": popupType
        ])
    }

    // MARK: - custom_ads

    static func customAds(
        placement: String,
        adStatus: String,
        adFormat: String,
        featureCategory: String? = nil,
        adNetwork: String = "admob",
        errorCode: String = "none"
    ) {
        emit("custom_ads", [
            "placement": placement,
            "ad_status": adStatus,
            "ad_format": adFormat,
            "screen_name": currentScreen,
            "feature_category": featureCategory ?? ScreenNames.featureCategory(for: currentScreen),
            "ad_network": adNetwork,
            "error_code": errorCode
        ])
    }

    // MARK: - app_error

    /// Sheet `app_error` with breadcrumbs (previous screen / previous action) and network status.
    static func appError(
        category: String,
        code: String,
        message: String,
        trigger: String? = nil,
        feature: String? = nil,
        isFatal: Bool
    ) {
        emit("app_error", [
            "error_category": category,
            "error_code": code,
            "error_message": sanitize(message),
            "screen_name": currentScreen,
            "feature_category": feature ?? ScreenNames.featureCategory(for: currentScreen),
            "trigger_action": trigger ?? lastAction,
            "previous_screen": previousScreen,
            "previous_action": previousAction,
            "network_status": NetStatus.shared.status,
            "is_fatal": isFatal ? "true" : "false"
        ])
    }

    /// ≤100 chars, no file paths or e-mail addresses (no PII in Analytics).
    static func sanitize(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "(/[^\\s/]+)+/?", with: "<path>", options: .regularExpression)
        s = s.replacingOccurrences(of: "[A-Z0-9._%+-]+@[A-Z0-9.-]+\\.[A-Z]{2,}", with: "<email>",
                                   options: [.regularExpression, .caseInsensitive])
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? "none" : String(s.prefix(100))
    }

    // MARK: - Subscriptions

    static func subscriptionEvent(
        status: String,
        planId: String,
        offerType: String = "standard_price",
        screen: String? = nil,
        billingErrorCode: String = "none"
    ) {
        emit("subscription_event", [
            "sub_status": status,
            "plan_id": planId,
            "offer_type": offerType,
            "screen_name": ScreenNames.resolve(screen ?? currentScreen),
            "billing_error_code": billingErrorCode
        ])
    }

    static func beginCheckout(itemID: String, value: Double, currency: String) {
        emit("begin_checkout", [
            AnalyticsParameterItemID: itemID,
            AnalyticsParameterValue: value,
            AnalyticsParameterCurrency: currency,
            AnalyticsParameterItems: [[AnalyticsParameterItemID: itemID, AnalyticsParameterPrice: value,
                                       AnalyticsParameterQuantity: 1] as [String: Any]]
        ])
    }

    /// Sheet `purchase`: transaction_id, item_id, value, currency (+ GA4 items for revenue reports).
    static func logPurchase(productID: String, value: Double, currency: String, transactionID: String) {
        emit("purchase", [
            AnalyticsParameterTransactionID: transactionID,
            AnalyticsParameterItemID: productID,
            AnalyticsParameterValue: value,
            AnalyticsParameterCurrency: currency,
            AnalyticsParameterItems: [[AnalyticsParameterItemID: productID, AnalyticsParameterItemName: productID,
                                       AnalyticsParameterPrice: value, AnalyticsParameterQuantity: 1] as [String: Any]]
        ])
    }

    /// Sheet user properties.
    static func setSubscriptionUserProperties(tier: String, isPaying: Bool) {
        Analytics.setUserProperty(tier, forName: "subscription_tier")
        Analytics.setUserProperty(isPaying ? "true" : "false", forName: "is_paying_user")
    }

    /// AdMob paid impressions are reported to GA4 automatically (`ad_impression`) once AdMob is linked
    /// to this Firebase project. Logging it here too would double-count revenue, so this is a no-op.
    static func logAdImpression(value: Double, currency: String, format: String, unitID: String) {}

    // MARK: - App lifecycle

    private static var backgroundAt: Date?

    static func foreground() {
        defer { backgroundAt = nil }
        guard backgroundAt != nil, gateOpen, hasViewedScreen else { return }
        // screen_exit(app_minimized) was sent on background; report the screen again on return.
        previousScreen = "app_background"
        emitView(currentScreen, entry: "app_resume",
                 category: ScreenNames.featureCategory(for: currentScreen), screenClass: nil)
    }

    static func background() {
        guard backgroundAt == nil else { return }
        backgroundAt = Date()
        if gateOpen && hasViewedScreen { emitExit(exitType: "app_minimized") }
    }

    static func bytes(_ n: Int64) -> Int { Int(min(max(n, 0), Int64(Int.max))) }
}

// MARK: - Network status for app_error (thread-safe, independent of the UI monitor)

final class NetStatus: @unchecked Sendable {
    static let shared = NetStatus()
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var _status = "unknown"
    private var started = false

    var status: String {
        lock.lock(); defer { lock.unlock() }
        if NetUtils.hotspotIP != nil { return "hotspot" }
        return _status
    }

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { [weak self] path in
            let s: String
            if path.status != .satisfied { s = "offline" }
            else if path.usesInterfaceType(.wifi) { s = "wifi" }
            else if path.usesInterfaceType(.cellular) { s = "mobile_data" }
            else { s = "other" }
            self?.lock.lock(); self?._status = s; self?.lock.unlock()
        }
        monitor.start(queue: DispatchQueue(label: "shareyou.netstatus"))
    }
}

// MARK: - SwiftUI helpers

private struct ScreenTrackModifier: ViewModifier {
    let name: String
    let entryMethod: String
    let featureCategory: String?

    func body(content: Content) -> some View {
        content
            .onAppear { AnalyticsService.screen(name, entryMethod: entryMethod, featureCategory: featureCategory) }
            .onDisappear { AnalyticsService.screenDisappeared(name) }
    }
}

extension View {
    /// screen_view on appear; screen_exit when the next screen replaces it, when a sheet/cover closes,
    /// or when the app goes to the background (app_minimized).
    func trackScreen(
        _ name: String,
        entryMethod: String = "navigation",
        featureCategory: String? = nil
    ) -> some View {
        modifier(ScreenTrackModifier(name: name, entryMethod: entryMethod, featureCategory: featureCategory))
    }
}
