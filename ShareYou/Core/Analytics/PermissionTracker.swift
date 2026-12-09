import Foundation
import Photos
import AVFoundation
import MediaPlayer

/// System permission requests that log the sheet `permission_event`:
/// prompt_shown → granted / denied when iOS shows its dialog, or permanently_denied when the user
/// already said no (iOS will not show the dialog again; the screen then offers Settings).
/// Already-granted permissions log nothing.
enum PermissionTracker {
    @MainActor private static var reportedDenied = Set<String>()

    private static func log(_ type: String, _ status: String, feature: String, trigger: String) async {
        await MainActor.run {
            if status == "permanently_denied" {
                // One report per session per permission (save-to-Photos runs once per received file).
                guard !reportedDenied.contains(type) else { return }
                reportedDenied.insert(type)
            }
            AnalyticsService.permissionEvent(type: type, status: status, featureCategory: feature, triggerSource: trigger)
        }
    }

    /// Photos access. `addOnly` for saving received files, `readWrite` for browsing / cleaning.
    static func photos(_ level: PHAccessLevel, feature: String, trigger: String = "feature_click") async -> PHAuthorizationStatus {
        let type = level == .addOnly ? "photos_add" : "photos"
        let current = PHPhotoLibrary.authorizationStatus(for: level)
        switch current {
        case .notDetermined:
            await log(type, "prompt_shown", feature: feature, trigger: trigger)
            let result = await PHPhotoLibrary.requestAuthorization(for: level)
            let ok = result == .authorized || result == .limited
            await log(type, ok ? "granted" : "denied", feature: feature, trigger: trigger)
            return result
        case .denied, .restricted:
            await log(type, "permanently_denied", feature: feature, trigger: trigger)
            return current
        default:
            return current
        }
    }

    static func camera(feature: String, trigger: String = "feature_click") async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return true
        case .notDetermined:
            await log("camera", "prompt_shown", feature: feature, trigger: trigger)
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            await log("camera", granted ? "granted" : "denied", feature: feature, trigger: trigger)
            return granted
        default:
            await log("camera", "permanently_denied", feature: feature, trigger: trigger)
            return false
        }
    }

    static func musicLibrary(feature: String = "player", trigger: String = "feature_click") async -> MPMediaLibraryAuthorizationStatus {
        let current = MPMediaLibrary.authorizationStatus()
        switch current {
        case .authorized:
            return current
        case .notDetermined:
            await log("media_library", "prompt_shown", feature: feature, trigger: trigger)
            let result = await withCheckedContinuation { c in MPMediaLibrary.requestAuthorization { c.resume(returning: $0) } }
            await log("media_library", result == .authorized ? "granted" : "denied", feature: feature, trigger: trigger)
            return result
        default:
            await log("media_library", "permanently_denied", feature: feature, trigger: trigger)
            return current
        }
    }

    /// "Open Settings" buttons on permission-denied screens.
    @MainActor static func openSettings(for type: String) {
        AnalyticsService.permissionEvent(type: type, status: "settings_redirect",
                                         triggerSource: "settings_button", popupType: "app_settings")
        UIHelpers.openSettings()
    }
}
