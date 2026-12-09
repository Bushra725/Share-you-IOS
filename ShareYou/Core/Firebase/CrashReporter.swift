import Foundation
import FirebaseCrashlytics
import FirebaseAnalytics

/// Thin wrapper so feature code does not import Firebase Crashlytics directly.
enum CrashReporter {
    static func log(_ message: String) {
        Crashlytics.crashlytics().log(message)
    }

    static func record(_ error: Error) {
        Crashlytics.crashlytics().record(error: error)
    }

    static func setUser(_ id: String?) {
        Crashlytics.crashlytics().setUserID(id ?? "")
        Analytics.setUserID(id)
    }

    static func setKey(_ key: String, _ value: Any) {
        Crashlytics.crashlytics().setCustomValue(value, forKey: key)
    }

    /// Settings › Debug › "Test crash". Run the app WITHOUT the debugger attached
    /// (stop in Xcode, open from the home screen), tap it, then reopen the app to upload the report.
    static func testCrash() -> Never {
        fatalError("Crash was triggered")
    }
}
