import Foundation
import FirebaseRemoteConfig

/// Remote Config. Interstitial keys match Android so one Firebase template controls both apps:
///  - ads_enabled, interstitial_ads_enabled
///  - interstitial_cooldown_ms (Android) or interstitial_cooldown_sec — Firebase only, no in-app value
///  - interstitial_session_cap (0 = no cap)
///  - reminders_enabled, reminder_first_hours, reminder_inactive_hours
@MainActor
final class RemoteConfigService: ObservableObject {
    static let shared = RemoteConfigService()

    @Published private(set) var forceUpdateVersion = "0.0.0"
    @Published private(set) var adsEnabled = true
    @Published private(set) var interstitialEnabled = true
    /// Seconds between the CLOSE of one full-screen ad and the next interstitial.
    /// Only ever comes from Firebase: `interstitial_cooldown_ms` (Android key), else `interstitial_cooldown_sec`.
    /// There is no in-app timer value: until a Firebase value has been activated on this device
    /// (`interstitialCooldownKnown`), interstitials are not shown at all. Activated values are stored
    /// on the device, so after the first successful fetch this is always the console value. 0 = no cooldown.
    @Published private(set) var interstitialCooldown: Double = 0
    @Published private(set) var interstitialCooldownKnown = false
    /// Max interstitials per app session. Remote key `interstitial_session_cap` (in-app default 3, 0 = no cap).
    @Published private(set) var interstitialSessionCap = 0
    @Published private(set) var remindersEnabled = true
    @Published private(set) var reminderFirstHours: Double = 24
    @Published private(set) var reminderSecondHours: Double = 72
    /// Where the cooldown came from: `remote_ms`, `remote_sec` or `not_fetched`.
    @Published private(set) var interstitialCooldownSource = "not_fetched"
    /// Last time values were activated from Firebase (fetch or real-time update).
    @Published private(set) var lastActivatedAt: Date?

    private var updateListener: ConfigUpdateListenerRegistration?
    private var fetching = false

    private lazy var rc: RemoteConfig = {
        let rc = RemoteConfig.remoteConfig()
        let settings = RemoteConfigSettings()
        #if DEBUG
        settings.minimumFetchInterval = 0
        #else
        // Foreground re-fetch is throttled to once a minute; real-time updates arrive immediately anyway.
        settings.minimumFetchInterval = 60
        #endif
        rc.configSettings = settings
        // Non-ad defaults only. The interstitial cooldown deliberately has NO in-app default.
        rc.setDefaults([
            "force_update_version": "0.0.0" as NSString,
            "ads_enabled": true as NSNumber,
            "interstitial_ads_enabled": true as NSNumber,
            "interstitial_session_cap": 3 as NSNumber,
            "reminders_enabled": true as NSNumber,
            "reminder_first_hours": 24 as NSNumber,
            "reminder_inactive_hours": 72 as NSNumber
        ])
        return rc
    }()

    var updateRequired: Bool {
        Self.compare(AppConfig.version, forceUpdateVersion) == .orderedAscending
    }

    /// Launch: apply values activated in an earlier run, fetch + activate the latest,
    /// then listen for real-time updates so console changes reach a running app within seconds.
    func fetch() async {
        apply()
        await refresh(reason: "launch")
        startRealtimeUpdates()
    }

    /// Called when the app returns to the foreground (real-time updates pause in the background).
    func refreshOnForeground() {
        Task { await refresh(reason: "foreground") }
    }

    /// Debug / manual: always fetch + activate so CD testing sees the latest Firebase cooldown.
    func forceRefresh() async {
        await refresh(reason: "force", allowConcurrent: true)
    }

    private func refresh(reason: String, allowConcurrent: Bool = false) async {
        if fetching && !allowConcurrent { return }
        fetching = true
        defer { fetching = false }
        do {
            let status = try await rc.fetchAndActivate()
            apply()
            Log.d("Remote Config \(reason) fetch status=\(status.rawValue) cooldown=\(interstitialCooldown)s source=\(interstitialCooldownSource)")
        } catch {
            Log.d("Remote Config \(reason) fetch failed: \(error.localizedDescription)")
            apply()
        }
    }

    private func startRealtimeUpdates() {
        guard updateListener == nil else { return }
        updateListener = rc.addOnConfigUpdateListener { [weak self] update, error in
            if let error {
                Log.d("Remote Config real-time error: \(error.localizedDescription)")
                return
            }
            Log.d("Remote Config real-time update keys=\(update?.updatedKeys.sorted() ?? [])")
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    _ = try await self.rc.activate()
                    self.apply()
                } catch {
                    Log.d("Remote Config activate failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func apply() {
        let version: String? = rc.configValue(forKey: "force_update_version").stringValue
        forceUpdateVersion = version ?? "0.0.0"
        adsEnabled = rc.configValue(forKey: "ads_enabled").boolValue
        applyInterstitialCooldown()
        interstitialEnabled = adsEnabled && interstitialCooldownKnown
            && rc.configValue(forKey: "interstitial_ads_enabled").boolValue
        interstitialSessionCap = max(0, rc.configValue(forKey: "interstitial_session_cap").numberValue.intValue)
        remindersEnabled = rc.configValue(forKey: "reminders_enabled").boolValue
        reminderFirstHours = max(1, rc.configValue(forKey: "reminder_first_hours").numberValue.doubleValue)
        reminderSecondHours = max(1, rc.configValue(forKey: "reminder_inactive_hours").numberValue.doubleValue)
        if rc.lastFetchStatus == .success { lastActivatedAt = rc.lastFetchTime }
        AdsManager.shared.applyRemoteLimits()
        LocalNotificationService.shared.rescheduleReminders()
    }

    /// `interstitial_cooldown_ms` (Android key) wins; `interstitial_cooldown_sec` is read when ms is not
    /// set in the console. Both are Firebase-only values.
    private func applyInterstitialCooldown() {
        let ms = rc.configValue(forKey: "interstitial_cooldown_ms")
        let sec = rc.configValue(forKey: "interstitial_cooldown_sec")
        if ms.source == .remote {
            interstitialCooldown = max(0, ms.numberValue.doubleValue / 1000)
            interstitialCooldownSource = "remote_ms"
            interstitialCooldownKnown = true
        } else if sec.source == .remote {
            interstitialCooldown = max(0, sec.numberValue.doubleValue)
            interstitialCooldownSource = "remote_sec"
            interstitialCooldownKnown = true
        } else {
            interstitialCooldown = 0
            interstitialCooldownSource = "not_fetched"
            interstitialCooldownKnown = false
        }
        Log.d("RC interstitial cooldown=\(interstitialCooldown)s source=\(interstitialCooldownSource)")
    }

    /// Numeric "1.2.10" style comparison.
    static func compare(_ a: String, _ b: String) -> ComparisonResult {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x < y { return .orderedAscending }
            if x > y { return .orderedDescending }
        }
        return .orderedSame
    }
}
