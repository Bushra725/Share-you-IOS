import Foundation
import FirebaseInAppMessaging

/// Firebase In-App Messaging — same campaign triggers as Android `Fiam.kt`.
/// Console campaigns can listen to Analytics events or these programmatic triggers.
/// Test on device: copy the Installation ID from Xcode logs (`I-IAM180017`) into
/// Firebase Console › In-App Messaging › Test on device.
@MainActor
enum InAppMessagingService {
    private static var ready = false
    private static var uiReady = false
    private static var pending: [String] = []

    /// Events mirrored into FIAM so campaigns fire without waiting on Analytics delay.
    private static let mirrorEvents: Set<String> = [
        "app_session_start",
        "transfer_done",
        "paywall_dismissed",
        "paywall_viewed",
        "paywall_view",
        "fiam_test"
    ]

    /// Call once after `FirebaseApp.configure()`.
    static func configure() {
        guard !ready else { return }
        let fiam = InAppMessaging.inAppMessaging()
        fiam.automaticDataCollectionEnabled = true
        // Suppress until first UI is ready — avoid racing splash / cold-start ads.
        fiam.messageDisplaySuppressed = true
        ready = true
        Log.d("In-App Messaging initialized (suppressed until UI ready)")
    }

    /// Call when the first screen is active (after splash / consent settle).
    static func onUIReady() {
        guard ready, !uiReady else { return }
        uiReady = true
        InAppMessaging.inAppMessaging().messageDisplaySuppressed = false
        Log.d("In-App Messaging unsuppressed")
        flushPending()
        trigger("app_session_start")
    }

    /// Programmatic trigger — event name must match the Console campaign.
    static func trigger(_ event: String) {
        let name = event.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        guard ready, uiReady else {
            if pending.count < 8, !pending.contains(name) { pending.append(name) }
            Log.d("FIAM queued triggerEvent(\(name)) until UI ready")
            return
        }
        fire(name)
    }

    /// Mirror Analytics event names that FIAM campaigns listen for.
    static func onAnalyticsEvent(_ name: String) {
        guard mirrorEvents.contains(name) else { return }
        trigger(name)
        // Android Console campaigns often use `paywall_viewed`.
        if name == "paywall_view" { trigger("paywall_viewed") }
    }

    /// DEBUG: fire test events for Console campaigns named `fiam_test`.
    static func debugTriggerTest() {
        onUIReady()
        trigger("fiam_test")
        trigger("app_session_start")
    }

    private static func flushPending() {
        let batch = pending
        pending.removeAll()
        Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            batch.forEach { fire($0) }
        }
    }

    private static func fire(_ name: String) {
        InAppMessaging.inAppMessaging().triggerEvent(name)
        Log.d("FIAM triggerEvent(\(name))")
    }
}
