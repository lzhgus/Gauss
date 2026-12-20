import Foundation

/// Central settings manager backed by UserDefaults.
/// Posts `Settings.didChangeNotification` whenever a value is modified.
final class Settings {
    static let shared = Settings()

    private let defaults = UserDefaults.standard

    // MARK: - Keys

    private enum Key: String {
        case precision
        case dateFormat
        case fontSize
        case alwaysOnTop
        case launchAtLogin
        case showWindowAtLaunch
        case showTotalBar
        case currencyUpdateInterval
        case appearanceMode
        case resultPaneWidth
        case showInDock
        case customNotesFolder
    }

    // MARK: - Properties

    /// Number of decimal places for formatted results (0-10, default 2).
    var precision: Int {
        get { defaults.object(forKey: Key.precision.rawValue) as? Int ?? 2 }
        set { defaults.set(newValue, forKey: Key.precision.rawValue); notify() }
    }

    /// Font size for the calculator text (default 13, range 10-24).
    var fontSize: CGFloat {
        get {
            let val = defaults.double(forKey: Key.fontSize.rawValue)
            return val > 0 ? CGFloat(val) : 13
        }
        set {
            let clamped = max(10, min(24, newValue))
            defaults.set(Double(clamped), forKey: Key.fontSize.rawValue)
            notify()
        }
    }

    /// Date display format string (default "MMM d, yyyy").
    var dateFormat: String {
        get { defaults.string(forKey: Key.dateFormat.rawValue) ?? "MMM d, yyyy" }
        set { defaults.set(newValue, forKey: Key.dateFormat.rawValue); notify() }
    }

    /// Whether the calculator window floats above all others.
    var alwaysOnTop: Bool {
        get { defaults.bool(forKey: Key.alwaysOnTop.rawValue) }
        set { defaults.set(newValue, forKey: Key.alwaysOnTop.rawValue); notify() }
    }

    /// Whether the app should launch at login.
    var launchAtLogin: Bool {
        get { defaults.bool(forKey: Key.launchAtLogin.rawValue) }
        set { defaults.set(newValue, forKey: Key.launchAtLogin.rawValue); notify() }
    }

    /// Whether the calculator window opens when the app starts (default true).
    /// Off suits launching at login: the app then waits in the menu bar for the hotkey.
    var showWindowAtLaunch: Bool {
        get { defaults.object(forKey: Key.showWindowAtLaunch.rawValue) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.showWindowAtLaunch.rawValue); notify() }
    }

    /// Whether the bottom total bar is visible (default true).
    var showTotalBar: Bool {
        get { defaults.object(forKey: Key.showTotalBar.rawValue) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.showTotalBar.rawValue); notify() }
    }

    /// Interval between currency rate updates, in seconds (default 4 hours).
    var currencyUpdateInterval: TimeInterval {
        get {
            let val = defaults.double(forKey: Key.currencyUpdateInterval.rawValue)
            return val > 0 ? val : 4 * 3600
        }
        set { defaults.set(newValue, forKey: Key.currencyUpdateInterval.rawValue); notify() }
    }

    /// Appearance mode: "system" (default), "light", or "dark".
    var appearanceMode: String {
        get { defaults.string(forKey: Key.appearanceMode.rawValue) ?? "system" }
        set { defaults.set(newValue, forKey: Key.appearanceMode.rawValue); notify() }
    }

    /// Custom result pane width in points (`0` means adaptive auto-width).
    var resultPaneWidth: CGFloat {
        get {
            let val = defaults.double(forKey: Key.resultPaneWidth.rawValue)
            return val > 0 ? CGFloat(val) : 0
        }
        set {
            let sanitized = newValue > 0 ? newValue : 0
            defaults.set(Double(sanitized), forKey: Key.resultPaneWidth.rawValue)
            notify()
        }
    }

    /// Whether Gauss appears in the Dock and Cmd+Tab switcher (default false = menu-bar only).
    var showInDock: Bool {
        get { defaults.bool(forKey: Key.showInDock.rawValue) }
        set { defaults.set(newValue, forKey: Key.showInDock.rawValue); notify() }
    }

    /// Optional custom folder path for storing/syncing `.gauss` notes (e.g. iCloud Drive / Dropbox / Obsidian Vault).
    /// `nil` uses the default `~/Library/Application Support/Gauss/notes` directory.
    var customNotesFolder: String? {
        get {
            guard let path = defaults.string(forKey: Key.customNotesFolder.rawValue),
                  !path.isEmpty else {
                return nil
            }
            return path
        }
        set {
            if let path = newValue, !path.isEmpty {
                defaults.set(path, forKey: Key.customNotesFolder.rawValue)
            } else {
                defaults.removeObject(forKey: Key.customNotesFolder.rawValue)
            }
            notify()
        }
    }

    // MARK: - Notification

    static let didChangeNotification = Notification.Name("SettingsDidChange")

    private func notify() {
        NotificationCenter.default.post(name: Settings.didChangeNotification, object: nil)
    }
}
