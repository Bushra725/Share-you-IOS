import UIKit
import UserNotifications
import FirebaseMessaging

/// Firebase Cloud Messaging: APNs registration, FCM token, topic subscription, notification taps.
/// Permission is asked on the onboarding notifications page (Allow / Not now), and can also be
/// requested later from Settings or after the first finished transfer if still undecided.
@MainActor
final class PushService: NSObject, ObservableObject {
    static let shared = PushService()
    static let topicUpdates = "shareyou_updates"

    @Published private(set) var authorization: UNAuthorizationStatus = .notDetermined

    func attach(application: UIApplication) {
        UNUserNotificationCenter.current().delegate = self
        Messaging.messaging().delegate = self
        // Registering for remote notifications does not show a prompt.
        application.registerForRemoteNotifications()
        Task { await refreshStatus() }
    }

    func refreshStatus() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorization = settings.authorizationStatus
    }

    /// Shows the system prompt (only possible while undecided) and logs the sheet `permission_event`:
    /// prompt_shown → granted / denied. If the user already denied it, iOS cannot show the prompt again,
    /// so this logs permanently_denied and returns false (callers may then offer Settings).
    @discardableResult
    func requestPermission(screen: String? = nil, triggerSource: String = "feature_click") async -> Bool {
        Prefs.shared.pushAsked = true
        await refreshStatus()
        switch authorization {
        case .authorized, .provisional, .ephemeral:
            return true
        case .denied:
            AnalyticsService.permissionEvent(type: "notifications", status: "permanently_denied",
                                             screen: screen, triggerSource: triggerSource)
            return false
        default:
            break
        }
        AnalyticsService.permissionEvent(type: "notifications", status: "prompt_shown",
                                         screen: screen, triggerSource: triggerSource)
        do {
            let granted = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .badge, .sound])
            await refreshStatus()
            if granted {
                UIApplication.shared.registerForRemoteNotifications()
                LocalNotificationService.shared.rescheduleReminders()
            }
            AnalyticsService.permissionEvent(type: "notifications", status: granted ? "granted" : "denied",
                                             screen: screen, triggerSource: triggerSource)
            return granted
        } catch {
            Log.e("Notification permission failed", error)
            AnalyticsService.permissionEvent(type: "notifications", status: "denied",
                                             screen: screen, triggerSource: triggerSource)
            return false
        }
    }

    /// Opens the app's page in iOS Settings (after a permanent deny).
    func openSettings() {
        AnalyticsService.permissionEvent(type: "notifications", status: "settings_redirect",
                                         triggerSource: "settings_button", popupType: "app_settings")
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }

    /// Called after a successful transfer: the first time only, ask nicely.
    func askAfterFirstTaskIfNeeded() {
        guard !Prefs.shared.pushAsked else { return }
        Task {
            await refreshStatus()
            guard authorization == .notDetermined else { return }
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            await requestPermission(triggerSource: "after_first_task")
        }
    }

    fileprivate func handleToken(_ token: String) {
        Prefs.shared.fcmToken = token
        Log.d("FCM token ready (\(token.prefix(12))…)")
        Messaging.messaging().subscribe(toTopic: PushService.topicUpdates) { error in
            if let error { Log.e("Topic subscribe failed", error) }
        }
        Task { await FirestoreService.shared.saveFCMToken(token) }
    }
}

extension PushService: MessagingDelegate {
    nonisolated func messaging(_ messaging: Messaging, didReceiveRegistrationToken fcmToken: String?) {
        guard let fcmToken, !fcmToken.isEmpty else { return }
        Task { @MainActor in self.handleToken(fcmToken) }
    }
}

extension PushService: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        // Report FCM delivery while the app is open (analytics `notification_foreground`).
        let info = notification.request.content.userInfo
        if info["gcm.message_id"] != nil {
            await MainActor.run { Messaging.messaging().appDidReceiveMessage(info) }
        }
        return [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let info = response.notification.request.content.userInfo
        let route = info["route"] as? String
        await MainActor.run {
            Messaging.messaging().appDidReceiveMessage(info)
            let local = !(response.notification.request.trigger is UNPushNotificationTrigger)
            AnalyticsService.log(.notificationOpen, ["source": local ? "local" : "push", "route": route ?? ""])
            if let route { Router.shared.openDeepLink(route) }
        }
    }
}
