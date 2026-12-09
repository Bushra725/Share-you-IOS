# Fixes on build 188

## 1. Remote Config
- Fetch + activate on launch, re-fetch every time the app returns to the foreground, and a real-time
  listener (`addOnConfigUpdateListener`) so a published change reaches a running app within seconds.
- Debug builds no longer ignore `ads_enabled` / `interstitial_ads_enabled`.
- Template: `Firebase/remoteconfig.template.json`.

## 2. Interstitial cooldown
- Removed the hardcoded 75 s (and the Debug 0 s). The only source is Firebase:
  `interstitial_cooldown_ms` (e.g. 30000), else `interstitial_cooldown_sec` (e.g. 30).
- Until a Firebase value has been activated on the device, interstitials are not shown.
- The timer now starts when the previous full-screen ad is CLOSED (`adDidDismissFullScreenContent`),
  not when it is presented, so ad running time is not counted. A pending placement wakes up exactly
  when the remaining time runs out. A new console value applies immediately.

## 3. Push / In-App Messaging
- SPM product was `FirebaseInAppMessaging`, which does not exist in Firebase 12/13 → fixed to
  `FirebaseInAppMessaging-Beta` (project file + `tools/generate_xcodeproj.py`). Module import stays
  `import FirebaseInAppMessaging`.
- Foreground FCM messages now call `Messaging.appDidReceiveMessage` (delivery analytics).
- FIAM campaigns: triggers `app_session_start`, `transfer_done`, `paywall_view`, `paywall_viewed`
  (programmatic) or any sheet event name (e.g. `feature_complete`).

## 4. Google Mobile Ads
- Pinned `minimumVersion = 13.13.0` (up to next major). Needs Xcode 16.x+ (Xcode 26 recommended).

## 5. ATT + consent
- UMP form (when required) → then ATT, in the first session after onboarding, as soon as no splash /
  ad is on screen. Retries if it could not be shown. Both log `permission_event`.

## 6. Analytics (sheet)
- See README › Analytics. Only sheet event names are sent; legacy names are translated or dropped.
- Cold start order: SplashScreen → Onboarding… → HomeScreen. Every screen_view is preceded by the
  screen_exit of the screen it replaces (navigation / back_pressed / tab_switch / app_minimized /
  task_abandoned). Sheets, covers and file previews report their own screens.
- One feature_start per run, deduplicated steps, one feature_complete per run (a multi-file transfer
  is one run with real item_count / data_size_mb / data_types).
- Removed duplicates: ui_click, sy_first_open / sy_session_start / sy_app_update, manual ad_impression,
  ad_show / ad_reward, consent_result every launch, double permission events.
