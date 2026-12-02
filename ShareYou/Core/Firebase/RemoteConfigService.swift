import Foundation
import FirebaseRemoteConfig

/// Remote Config with safe in-app defaults. Interstitial keys match Android so one
/// Firebase template controls both apps:
///  - ads_enabled, interstitial_ads_enabled
///  - interstitial_cooldown_ms (Android). `interstitial_cooldown_sec` is still read if ms is 0.
///  - interstitial_session_cap
///  - reminders_enabled, reminder_first_hours, reminder_inactive_hours
@MainActor
final class RemoteConfigService: ObservableObject {
    static let shared = RemoteConfigService()

    @Published private(set) var forceUpdateVersion = "0.0.0"
    @Published private(set) var adsEnabled = true
    @Published private(set) var interstitialEnabled = true
    /// Seconds between two interstitial ads. From `interstitial_cooldown_ms`.
    /// Remote `0` = no cooldown (same as Android). Missing remote → in-app fallback.
    @Published private(set) var interstitialCooldown: Double = {
        #if DEBUG
        0 // Debug: no wait between test interstitials
        #else
        75
        #endif
    }()
    /// Max interstitials per app session. Remote key `interstitial_session_cap` (use 2 or 3).
    @Published private(set) var interstitialSessionCap = 3
    @Published private(set) var remindersEnabled = true
    @Published private(set) var reminderFirstHours: Double = 24
    @Published private(set) var reminderSecondHours: Double = 72
    /// Last applied cooldown source for debugging (`remote` / `default` / `static`).
    @Published private(set) var interstitialCooldownSource = "default"

    private lazy var rc: RemoteConfig = {
        let rc = RemoteConfig.remoteConfig()
        let settings = RemoteConfigSettings()
        #if DEBUG
        settings.minimumFetchInterval = 0
        #else
        // Keep Release responsive to console changes without hammering the backend.
        settings.minimumFetchInterval = 60
        #endif
        rc.configSettings = settings
        #if DEBUG
        let defaultCooldownMs = 0 as NSNumber
        #else
        let defaultCooldownMs = 75_000 as NSNumber
        #endif
        rc.setDefaults([
            "force_update_version": "0.0.0" as NSString,
            "ads_enabled": true as NSNumber,
            "interstitial_ads_enabled": true as NSNumber,
            "interstitial_cooldown_ms": defaultCooldownMs,
            "interstitial_cooldown_sec": 0 as NSNumber,
            "interstitial_session_cap": 3 as NSNumber,
            "reminders_enabled": true as NSNumber,
            "reminder_first_hours": 24 as NSNumber,
            "reminder_inactive_hours": 72 as NSNumber
        ])
        return rc
    }()

    private var fallbackCooldownSec: Double {
        #if DEBUG
        0
        #else
        75
        #endif
    }

    var updateRequired: Bool {
        Self.compare(AppConfig.version, forceUpdateVersion) == .orderedAscending
    }

    func fetch() async {
        apply() // defaults / last activated values first
        do {
            let status = try await rc.fetchAndActivate()
            apply()
            Log.d("Remote Config fetch OK status=\(status.rawValue) cooldown_ms=\(Int(interstitialCooldown * 1000)) source=\(interstitialCooldownSource)")
        } catch {
            Log.d("Remote Config fetch failed: \(error.localizedDescription)")
            apply()
        }
    }

    private func apply() {
        let version: String? = rc.configValue(forKey: "force_update_version").stringValue
        forceUpdateVersion = version ?? "0.0.0"
        adsEnabled = rc.configValue(forKey: "ads_enabled").boolValue
        interstitialEnabled = adsEnabled && rc.configValue(forKey: "interstitial_ads_enabled").boolValue
        applyInterstitialCooldown()
        let cap = rc.configValue(forKey: "interstitial_session_cap").numberValue.intValue
        // Prefer console value; if missing/invalid, pick 2–3 at random (same target range).
        interstitialSessionCap = cap > 0 ? min(20, max(1, cap)) : Int.random(in: 2...3)
        remindersEnabled = rc.configValue(forKey: "reminders_enabled").boolValue
        reminderFirstHours = max(1, rc.configValue(forKey: "reminder_first_hours").numberValue.doubleValue)
        reminderSecondHours = max(1, rc.configValue(forKey: "reminder_inactive_hours").numberValue.doubleValue)
        AdsManager.shared.applyRemoteLimits()
        LocalNotificationService.shared.rescheduleReminders()
    }

    /// Matches Android: remote `0` = no cooldown; only unknown/static falls back.
    private func applyInterstitialCooldown() {
        let msVal = rc.configValue(forKey: "interstitial_cooldown_ms")
        switch msVal.source {
        case .remote, .default:
            // Milliseconds from console or in-app defaults. Allow 0…600_000.
            let ms = msVal.numberValue.doubleValue
            interstitialCooldown = min(600, max(0, ms / 1000))
            interstitialCooldownSource = msVal.source == .remote ? "remote" : "default"
        default:
            // Key not present — try legacy seconds, else built-in fallback.
            let secVal = rc.configValue(forKey: "interstitial_cooldown_sec")
            if secVal.source == .remote || secVal.source == .default {
                interstitialCooldown = min(600, max(0, secVal.numberValue.doubleValue))
                interstitialCooldownSource = secVal.source == .remote ? "remote_sec" : "default_sec"
            } else {
                interstitialCooldown = fallbackCooldownSec
                interstitialCooldownSource = "static"
            }
        }
        Log.d("RC interstitial_cooldown_ms=\(Int(interstitialCooldown * 1000)) source=\(interstitialCooldownSource)")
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
