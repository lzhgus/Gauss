import Cocoa
import GaussEngine
import KeyboardShortcuts
import Sparkle

extension KeyboardShortcuts.Name {
    static let toggleGauss = Self("toggleGauss", default: .init(.space, modifiers: .control))
}


/// Parsed actions dispatched from `gauss://` URLs and `.gauss` files.
enum GaussURLAction: Equatable {
    case evaluate(String)
    case openText(String)
    case openFile(URL)
}

class AppDelegate: NSObject, NSApplicationDelegate {

    private var menuBarController: MenuBarController!
    private var calculatorWindow: CalculatorWindowController!
    private var currencyUpdater: CurrencyUpdater!
    private var preferencesWindow: PreferencesWindowController?
    private var updaterController: SPUStandardUpdaterController!
    private var pendingURLs: [URL] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        debugLog("applicationDidFinishLaunching START")

        // Initialize the engine
        let engine: GaussEngine
        do {
            engine = try GaussEngine()
        } catch {
            debugLog("Failed to initialize GaussEngine: \(error)")
            // Show alert so user sees the error
            let alert = NSAlert()
            alert.messageText = "Failed to start Gauss"
            alert.informativeText = "\(error)"
            alert.alertStyle = .critical
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        debugLog("GaussEngine initialized successfully")

        // Create the menu bar controller FIRST (so it shows even if window setup fails)
        menuBarController = MenuBarController()
        debugLog("MenuBarController created")

        // Initialize Sparkle auto-updater (skip starting automatically under XCTest)
        let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        updaterController = SPUStandardUpdaterController(
            startingUpdater: !isRunningTests,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        debugLog("SPUStandardUpdaterController created (startingUpdater=\(!isRunningTests))")

        // Build standard MainMenu (App / Edit / Window) for native macOS shortcuts
        setupMainMenu()

        // Apply menu bar / Dock activation policy
        if !isRunningTests {
            applyActivationPolicy()
        }

        // Create the calculator window controller
        calculatorWindow = CalculatorWindowController(engine: engine)
        debugLog("CalculatorWindowController created")

        // Create the currency updater and hook it up to the menu bar & calculator window
        currencyUpdater = CurrencyUpdater(currencyConverter: engine.currencyConverter)
        currencyUpdater.onRatesUpdated = { [weak self] statusText in
            self?.menuBarController.updateCurrencyStatus(statusText)
            if statusText != "Offline" {
                self?.calculatorWindow.reevaluateCurrentDocument()
            }
        }
        debugLog("CurrencyUpdater created")

        menuBarController.onToggleWindow = { [weak self] in
            self?.toggleWindow()
        }
        menuBarController.onNewCalculation = { [weak self] in
            self?.newCalculation()
        }
        menuBarController.onShowPreferences = { [weak self] in
            self?.showPreferences()
        }
        menuBarController.onCheckForUpdates = { [weak self] in
            self?.checkForUpdates()
        }
        menuBarController.canCheckForUpdates = { [weak self] in
            self?.updaterController.updater.canCheckForUpdates ?? false
        }
        menuBarController.isWindowVisible = { [weak self] in
            self?.calculatorWindow.window?.isVisible ?? false
        }

        // Register global hotkey
        KeyboardShortcuts.onKeyUp(for: .toggleGauss) { [weak self] in
            self?.toggleFromHotkey()
        }

        // Apply initial settings to engine formatter
        applyFormatterSettings(engine: engine)

        // Apply initial appearance mode
        applyAppearance()

        // Apply initial always-on-top setting
        if Settings.shared.alwaysOnTop {
            calculatorWindow.window?.level = .floating
        }

        // Apply initial currency update interval
        currencyUpdater.updateInterval = Settings.shared.currencyUpdateInterval

        // Listen for settings changes
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(settingsDidChange),
            name: Settings.didChangeNotification,
            object: nil
        )

        // With the setting off the app starts silently in the menu bar and waits for the hotkey.
        if Settings.shared.showWindowAtLaunch {
            calculatorWindow.showWindow(nil)
        }

        // Replay any URLs or .gauss files received during cold launch
        if !pendingURLs.isEmpty {
            let queued = pendingURLs
            pendingURLs.removeAll()
            for url in queued {
                handleIncomingURL(url)
            }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard calculatorWindow != nil else {
            pendingURLs.append(contentsOf: urls)
            return
        }
        for url in urls {
            handleIncomingURL(url)
        }
    }

    /// Parses a `gauss://` URL or `file://.../*.gauss` URL into a structured action.
    static func parseIncomingURL(_ url: URL) -> GaussURLAction? {
        if url.isFileURL {
            guard url.pathExtension.lowercased() == "gauss" else { return nil }
            return .openFile(url)
        }

        guard url.scheme?.lowercased() == "gauss",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }

        let host = (components.host ?? "").lowercased()
        let queryItems = components.queryItems ?? []
        func queryValue(_ names: [String]) -> String? {
            for name in names {
                if let val = queryItems.first(where: { $0.name.lowercased() == name })?.value,
                   !val.isEmpty {
                    return val
                }
            }
            return nil
        }

        switch host {
        case "eval", "evaluate", "calc":
            guard let expr = queryValue(["q", "expr", "text"]) else { return nil }
            return .evaluate(expr)
        case "open", "new":
            let text = queryValue(["text", "q"]) ?? ""
            return .openText(text)
        default:
            return nil
        }
    }

    /// Applies a parsed `gauss://` or `.gauss` URL to the given window controller.
    @discardableResult
    static func applyIncomingURL(
        _ url: URL,
        to windowController: CalculatorWindowController
    ) -> Bool {
        guard let action = parseIncomingURL(url) else { return false }
        switch action {
        case .evaluate(let expr):
            windowController.appendExpression(expr)
            return true
        case .openText(let text):
            windowController.openNoteWithContent(text)
            return true
        case .openFile(let fileURL):
            return windowController.openGaussFile(at: fileURL)
        }
    }

    @discardableResult
    func handleIncomingURL(_ url: URL, activate: Bool = true) -> Bool {
        guard let windowController = calculatorWindow else { return false }
        let handled = Self.applyIncomingURL(url, to: windowController)
        if handled && activate {
            showCalculator()
        }
        return handled
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showCalculator()
        }
        return true
    }

    // MARK: - Window Management

    func toggleWindow() {
        guard let window = calculatorWindow.window else { return }
        if window.isVisible {
            hideCalculator()
        } else {
            showCalculator()
        }
    }

    /// The hotkey hides the calculator only when it is in front; a window left
    /// behind other apps is brought forward instead of being hidden.
    private func toggleFromHotkey() {
        guard let window = calculatorWindow.window else { return }
        if window.isKeyWindow && NSApp.isActive {
            hideCalculator()
        } else {
            showCalculator()
        }
    }

    private func showCalculator() {
        NSApp.unhide(nil)
        calculatorWindow.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func hideCalculator() {
        calculatorWindow.window?.orderOut(nil)
        // Hiding the app hands keyboard focus back to the app that was in front before.
        NSApp.hide(nil)
    }

    private func newCalculation() {
        calculatorWindow.createNewNote()
        showCalculator()
    }

    // MARK: - Main Menu & Activation Policy

    func setupMainMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "Gauss")
        appMenu.addItem(withTitle: "About Gauss", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let prefsItem = NSMenuItem(title: "Preferences\u{2026}", action: #selector(openPreferencesAction), keyEquivalent: ",")
        prefsItem.target = self
        appMenu.addItem(prefsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Gauss", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthersItem = NSMenuItem(title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthersItem)
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Gauss", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // Edit menu
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // Window menu
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    @objc private func openPreferencesAction() {
        showPreferences()
    }

    func applyActivationPolicy() {
        let desiredPolicy: NSApplication.ActivationPolicy = Settings.shared.showInDock ? .regular : .accessory
        if NSApp.activationPolicy() != desiredPolicy {
            NSApp.setActivationPolicy(desiredPolicy)
            if desiredPolicy == .regular {
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    // MARK: - Preferences

    func showPreferences() {
        if preferencesWindow == nil {
            preferencesWindow = PreferencesWindowController()
        }
        NSApp.unhide(nil)
        preferencesWindow?.showWindow(nil)
        preferencesWindow?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func checkForUpdates() {
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        updaterController.checkForUpdates(nil)
    }

    // MARK: - Settings

    @objc private func settingsDidChange() {
        let settings = Settings.shared

        // Update window level
        calculatorWindow.window?.level = settings.alwaysOnTop ? .floating : .normal

        // Update formatter on the engine
        calculatorWindow.applySettings()

        // Update currency update interval
        currencyUpdater.updateInterval = settings.currencyUpdateInterval

        // Apply appearance mode
        applyAppearance()

        // Apply Dock visibility policy (skip under XCTest)
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            applyActivationPolicy()
        }
    }

    private func applyAppearance() {
        let mode = Settings.shared.appearanceMode
        switch mode {
        case "light":
            NSApp.appearance = NSAppearance(named: .aqua)
        case "dark":
            NSApp.appearance = NSAppearance(named: .darkAqua)
        default:
            NSApp.appearance = nil // follow system
        }
    }

    private func applyFormatterSettings(engine: GaussEngine) {
        engine.formatter.maxDecimalPlaces = Settings.shared.precision
        engine.formatter.dateFormatString = Settings.shared.dateFormat
    }
}
