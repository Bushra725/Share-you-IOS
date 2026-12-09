import Foundation

/// Canonical analytics screen names (aligned with Android `ScreenNames`).
/// Used for `screen_view`, `screen_exit`, and `previous_screen`.
enum ScreenNames {
    static let splash = "SplashScreen"
    static let home = "HomeScreen"
    static let files = "FilesScreen"
    static let player = "PlayerLibraryScreen"
    static let tools = "ToolsScreen"
    static let me = "MeProfileScreen"
    static let onboardingWelcome = "OnboardingWelcomeScreen"
    static let onboardingNotifications = "OnboardingNotificationScreen"
    static let onboardingPermission = "OnboardingPermissionScreen"
    static let send = "SendFilePickerScreen"
    static let receive = "ReceiveWaitingScreen"
    static let transfer = "TransferProgressScreen"
    static let group = "GroupShareScreen"
    static let connect = "SendConnectScreen"
    static let pc = "PcConnectScreen"
    static let history = "TransferHistoryScreen"
    static let settings = "SettingsScreen"
    static let account = "AccountScreen"
    static let about = "AboutScreen"
    static let safebox = "SafeboxScreen"
    static let converter = "ConverterScreen"
    static let convertJob = "ConverterJobScreen"
    static let clean = "CleanerHomeScreen"
    static let category = "CategoryScreen"
    static let browser = "FileBrowserScreen"
    static let largeFiles = "LargeFilesScreen"
    static let music = "MusicNowPlayingScreen"
    static let videos = "VideoLibraryScreen"
    static let videoPlayer = "VideoPlayerScreen"
    static let nowPlaying = "MusicNowPlayingScreen"
    static let premium = "PremiumPaywallScreen"
    static let forceUpdate = "ForceUpdateScreen"
    static let localPicker = "LocalFilePickerScreen"
    static let safeboxResetPin = "SafeboxResetPinScreen"
    static let safeboxSettings = "SafeboxSettingsScreen"
    static let notifPrompt = "NotificationPromptScreen"
    static let filePreview = "FilePreviewScreen"

    /// Map a short route / legacy id to the canonical `*Screen` name.
    static func resolve(_ raw: String) -> String {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty { return "UnknownScreen" }
        if key.hasSuffix("Screen"), !key.contains("/"), !key.contains("{") { return String(key.prefix(100)) }
        switch key {
        case "splash": return splash
        case "home", "tab_home": return home
        case "files", "tab_files": return files
        case "player", "tab_player": return player
        case "tools", "tab_tools": return tools
        case "me", "tab_me": return me
        case "onboarding", "onboarding_welcome": return onboardingWelcome
        case "onboarding_notifications", "onboarding_2": return onboardingNotifications
        case "onboarding_permission": return onboardingPermission
        case "send", "send_select": return send
        case "receive": return receive
        case "transfer", "transfer_session": return transfer
        case "group", "group_share": return group
        case "connect": return connect
        case "pc", "connect_pc": return pc
        case "history": return history
        case "settings": return settings
        case "account": return account
        case "about": return about
        case "safebox": return safebox
        case "converter": return converter
        case "convert_job": return convertJob
        case "clean": return clean
        case "file_category", "category": return category
        case "file_browser", "browser": return browser
        case "large_files": return largeFiles
        case "music": return music
        case "videos": return videos
        case "video_player": return videoPlayer
        case "now_playing": return nowPlaying
        case "premium", "paywall": return premium
        case "force_update": return forceUpdate
        case "local_file_picker": return localPicker
        case "safebox_reset_pin": return safeboxResetPin
        case "safebox_settings": return safeboxSettings
        case "notif_prompt": return notifPrompt
        default:
            return pascalScreen(key)
        }
    }

    static func featureCategory(for screen: String) -> String {
        let s = resolve(screen)
        switch s {
        case send, receive, transfer, connect, localPicker, history: return "file_transfer"
        case group: return "group_share"
        case pc: return "pc_share"
        case converter, convertJob: return "converter"
        case clean: return "cleaner"
        case safebox, safeboxResetPin, safeboxSettings: return "safebox"
        case player, music, videos, videoPlayer, nowPlaying: return "player"
        case files, category, browser, largeFiles: return "files"
        case premium: return "premium"
        case account: return "account"
        case onboardingWelcome, onboardingNotifications, onboardingPermission, notifPrompt: return "onboarding"
        default: return "general_navigation"
        }
    }

    /// screen_class: the SwiftUI view that renders the screen (e.g. HomeScreen → HomeView).
    static func screenClass(for screen: String) -> String {
        let s = resolve(screen)
        let base = s.hasSuffix("Screen") ? String(s.dropLast("Screen".count)) : s
        return base + "View"
    }

    private static func pascalScreen(_ path: String) -> String {
        let base = path.split(separator: "/").first.map(String.init) ?? path
        let pascal = base
            .replacingOccurrences(of: "-", with: "_")
            .split(separator: "_")
            .filter { !$0.isEmpty }
            .map { part -> String in
                let s = String(part)
                return s.prefix(1).uppercased() + s.dropFirst().lowercased()
            }
            .joined()
        let name = pascal.isEmpty ? "Unknown" : pascal
        return name.hasSuffix("Screen") ? name : "\(name)Screen"
    }
}
