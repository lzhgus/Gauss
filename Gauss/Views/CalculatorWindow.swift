import Cocoa
import GaussEngine

/// The main calculator window controller.
/// Manages the CalcTextView, draggable divider, ResultView, TotalBar, and NotesListPopover.
final class CalculatorWindowController: NSWindowController {

    private let engine: GaussEngine
    private(set) var calcTextView: CalcTextView!
    private(set) var resultView: ResultView!
    private(set) var totalBar: TotalBar!
    private var dividerHandle: DividerDragView!
    private var editorContainer: NSView!
    private var notesButton: NSButton?
    private var notesPopover: NSPopover?
    private var notesPopoverController: NotesListPopoverController?
    private var lineResults: [GaussEngine.LineResult] = []
    private let syntaxHighlighter = SyntaxHighlighter()
    let documentController: DocumentController
    private var isEvaluating = false
    private var liveTimeTimer: Timer?
    private var appliedCustomNotesFolder: String?

    // MARK: - Background Large-Document Evaluation
    static let asyncEvaluationLineThreshold = 80
    private let evaluationQueue = DispatchQueue(label: "com.gauss.evaluation", qos: .userInitiated)
    private var evaluationGeneration: Int = 0
    private var asyncDebounceWorkItem: DispatchWorkItem?

    // MARK: - Position Persistence Keys
    private static let frameKey = "GaussWindowFrame"

    init(engine: GaussEngine, documentController: DocumentController = DocumentController()) {
        self.engine = engine
        self.documentController = documentController
        self.appliedCustomNotesFolder = Settings.shared.customNotesFolder

        // Create the window
        let contentRect = CalculatorWindowController.restoredFrame()
            ?? NSRect(x: 0, y: 0, width: 480, height: 400)

        let styleMask: NSWindow.StyleMask = [.titled, .closable, .resizable, .miniaturizable]
        let window = NSWindow(
            contentRect: contentRect,
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        window.title = "Gauss"
        window.minSize = NSSize(width: 320, height: 200)
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("GaussMainWindow")

        // Center if there's no saved frame
        if CalculatorWindowController.restoredFrame() == nil {
            window.center()
        }

        super.init(window: window)

        window.delegate = self
        setupContentView()
        setupTitlebarAccessory()
        documentController.onExternalChange = { [weak self] in
            self?.reloadActiveNoteFromDisk()
        }
        loadSavedDocument()
        startLiveTimeTimer()

        // Observe settings changes directly
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onSettingsChanged),
            name: Settings.didChangeNotification,
            object: nil
        )
    }

    deinit {
        asyncDebounceWorkItem?.cancel()
        liveTimeTimer?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func onSettingsChanged() {
        applySettings()
    }

    // MARK: - Low-Power 60s Live Time Refresh

    private func startLiveTimeTimer() {
        let timer = Timer.scheduledTimer(withTimeInterval: 60.0, repeats: true) { [weak self] _ in
            self?.refreshLiveTimeIfNeeded()
        }
        timer.tolerance = 5.0
        liveTimeTimer = timer
    }

    private func refreshLiveTimeIfNeeded() {
        guard let window = window, window.isVisible, let textView = calcTextView else { return }
        guard Self.documentNeedsLiveTimeRefresh(textView.string) else { return }
        reevaluateCurrentDocument()
    }

    static func documentNeedsLiveTimeRefresh(_ text: String) -> Bool {
        TimeZoneConverter.containsLiveTimeExpression(text)
    }

    // MARK: - Document Persistence & Multi-Note Switching

    private func loadSavedDocument() {
        let saved = documentController.loadCurrent()
        calcTextView.string = saved
        evaluateAndRefresh(saved, save: false)
    }

    override func showWindow(_ sender: Any?) {
        let wasVisible = window?.isVisible ?? false
        super.showWindow(sender)
        if !wasVisible {
            moveCaretToFreshLine()
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.resultView.update(with: self.lineResults, textView: self.calcTextView)
        }
    }

    /// Puts the caret on an empty line at the end of the document, so a new expression
    /// can be typed right away while the earlier lines stay visible above it.
    private func moveCaretToFreshLine() {
        window?.makeFirstResponder(calcTextView)
        let end = NSRange(location: (calcTextView.string as NSString).length, length: 0)
        calcTextView.setSelectedRange(end)
        if Self.needsFreshLine(calcTextView.string) {
            // insertText goes through didChangeText, so the document is re-evaluated and saved.
            calcTextView.insertText("\n", replacementRange: end)
        }
        calcTextView.scrollRangeToVisible(calcTextView.selectedRange())
    }

    /// A newline is added only when the last line has text, so repeated opening
    /// does not pile up empty lines.
    static func needsFreshLine(_ text: String) -> Bool {
        !text.isEmpty && !text.hasSuffix("\n")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Frame Persistence

    private static func restoredFrame() -> NSRect? {
        let str = UserDefaults.standard.string(forKey: frameKey)
        return str.flatMap { NSRectFromString($0) != .zero ? NSRectFromString($0) : nil }
    }

    private func saveFrame() {
        if let frame = window?.frame {
            UserDefaults.standard.set(NSStringFromRect(frame), forKey: CalculatorWindowController.frameKey)
        }
    }

    // MARK: - Content View Setup

    private func setupContentView() {
        guard let window = window else { return }

        // Visual effect view for Liquid Glass background
        let visualEffect = NSVisualEffectView()
        visualEffect.blendingMode = .behindWindow
        visualEffect.material = .sidebar
        visualEffect.state = .active
        window.contentView = visualEffect

        // Main vertical stack: editor area + total bar
        let mainStack = NSStackView()
        mainStack.orientation = .vertical
        mainStack.alignment = .width
        mainStack.spacing = 0
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        visualEffect.addSubview(mainStack)

        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: visualEffect.topAnchor),
            mainStack.bottomAnchor.constraint(equalTo: visualEffect.bottomAnchor),
            mainStack.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor),
            mainStack.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor),
        ])

        // Editor area: CalcTextView (left) + Draggable Divider + ResultView (right)
        editorContainer = setupEditorArea()
        mainStack.addArrangedSubview(editorContainer)

        // Bottom total bar
        totalBar = TotalBar()
        totalBar.translatesAutoresizingMaskIntoConstraints = false
        totalBar.onTotalCopied = { [weak self] formatted in
            self?.showCopyToast(formatted)
        }
        totalBar.isHidden = !Settings.shared.showTotalBar
        mainStack.addArrangedSubview(totalBar)

        // The editor area should fill available space
        editorContainer.setContentHuggingPriority(.defaultLow, for: .vertical)
    }

    private func setupEditorArea() -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false

        // Create the CalcTextView
        calcTextView = CalcTextView()
        calcTextView.completionProvider = engine.completionProvider
        calcTextView.onTextChanged = { [weak self] text in
            self?.handleTextChanged(text)
        }
        calcTextView.calculatorLayoutManager?.onLayoutDidUpdate = { [weak self] in
            guard let self, !self.isEvaluating else { return }
            self.resultView.syncLineMetrics(from: self.calcTextView)
        }

        // Scroll view for the text view
        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.autohidesScrollers = true

        calcTextView.minSize = NSSize(width: 0, height: 0)
        calcTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        calcTextView.isVerticallyResizable = true
        calcTextView.isHorizontallyResizable = false
        calcTextView.autoresizingMask = [.width]

        scrollView.documentView = calcTextView

        // ResultView as a column to the right of the editor
        resultView = ResultView()
        resultView.translatesAutoresizingMaskIntoConstraints = false
        resultView.customWidth = Settings.shared.resultPaneWidth
        resultView.attachWidthConstraint()
        resultView.onResultCopied = { [weak self] formatted in
            self?.showCopyToast(formatted)
        }

        // Draggable divider hotzone centered along resultView's leading edge
        dividerHandle = DividerDragView()
        dividerHandle.translatesAutoresizingMaskIntoConstraints = false
        dividerHandle.onDrag = { [weak self] windowPoint in
            self?.handleDividerDrag(atWindowPoint: windowPoint)
        }
        dividerHandle.onDragEnd = { [weak self] in
            self?.persistDividerWidth()
        }
        dividerHandle.onDoubleClick = { [weak self] in
            self?.resetDividerToAdaptive()
        }

        container.addSubview(scrollView)
        container.addSubview(resultView)
        container.addSubview(dividerHandle)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: container.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: resultView.leadingAnchor),

            resultView.topAnchor.constraint(equalTo: container.topAnchor),
            resultView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            resultView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),

            dividerHandle.topAnchor.constraint(equalTo: container.topAnchor),
            dividerHandle.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            dividerHandle.centerXAnchor.constraint(equalTo: resultView.leadingAnchor),
            dividerHandle.widthAnchor.constraint(equalToConstant: 8),
        ])

        // Sync scroll position
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(scrollViewBoundsChanged),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )

        return container
    }

    // MARK: - Divider Dragging

    private func handleDividerDrag(atWindowPoint windowPoint: NSPoint) {
        let localPoint = editorContainer.convert(windowPoint, from: nil)
        let available = editorContainer.bounds.width
        let desiredWidth = available - 12 - localPoint.x
        let clamped = ResultView.clampedCustomWidth(desiredWidth, available: available)
        resultView.customWidth = clamped
        resultView.update(with: lineResults, textView: calcTextView)
    }

    private func persistDividerWidth() {
        if resultView.customWidth > 0 {
            Settings.shared.resultPaneWidth = resultView.customWidth
        }
    }

    func resetDividerToAdaptive() {
        resultView.customWidth = 0
        Settings.shared.resultPaneWidth = 0
        resultView.update(with: lineResults, textView: calcTextView)
    }

    // MARK: - Toolbar Buttons (Notes list, +, and ≡ in titlebar area)

    private func setupTitlebarAccessory() {
        guard let window = window else { return }

        window.titlebarAppearsTransparent = true

        let buttonStack = NSStackView()
        buttonStack.orientation = .horizontal
        buttonStack.spacing = 6
        buttonStack.translatesAutoresizingMaskIntoConstraints = false

        let listBtn = NSButton()
        if let listImg = NSImage(systemSymbolName: "list.bullet", accessibilityDescription: "Notes") {
            listBtn.image = listImg
        } else {
            listBtn.title = "☰"
        }
        listBtn.bezelStyle = .recessed
        listBtn.isBordered = false
        listBtn.contentTintColor = .secondaryLabelColor
        listBtn.target = self
        listBtn.action = #selector(notesButtonClicked)
        listBtn.toolTip = "Notes (⌘L)"
        listBtn.setAccessibilityIdentifier("notesListButton")
        self.notesButton = listBtn

        let newButton = NSButton(title: "+", target: self, action: #selector(newSessionClicked))
        newButton.bezelStyle = .recessed
        newButton.font = NSFont.systemFont(ofSize: 16, weight: .medium)
        newButton.isBordered = false
        newButton.contentTintColor = .secondaryLabelColor
        newButton.toolTip = "New Note (⌘N)"

        let menuButton = NSButton(title: "≡", target: self, action: #selector(menuButtonClicked(_:)))
        menuButton.bezelStyle = .recessed
        menuButton.font = NSFont.systemFont(ofSize: 18, weight: .medium)
        menuButton.isBordered = false
        menuButton.contentTintColor = .secondaryLabelColor
        menuButton.toolTip = "More Options"

        buttonStack.addArrangedSubview(listBtn)
        buttonStack.addArrangedSubview(newButton)
        buttonStack.addArrangedSubview(menuButton)

        if let titlebarView = window.standardWindowButton(.closeButton)?.superview {
            titlebarView.addSubview(buttonStack)
            NSLayoutConstraint.activate([
                buttonStack.centerYAnchor.constraint(equalTo: titlebarView.centerYAnchor),
                buttonStack.trailingAnchor.constraint(equalTo: titlebarView.trailingAnchor, constant: -10),
            ])
        }
    }

    @objc private func notesButtonClicked() {
        toggleNotesPopover()
    }

    @objc private func newSessionClicked() {
        createNewNote()
    }

    @objc private func menuButtonClicked(_ sender: NSButton) {
        let menu = NSMenu()
        let prefsItem = NSMenuItem(title: "Preferences...", action: #selector(openPreferences), keyEquivalent: ",")
        prefsItem.keyEquivalentModifierMask = .command
        menu.addItem(prefsItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Export...", action: #selector(exportDocument), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Copy All to Clipboard", action: #selector(copyAllToClipboard), keyEquivalent: ""))

        let buttonBottomRight = sender.convert(NSPoint(x: sender.bounds.width, y: sender.bounds.height), to: nil)
        let screenPoint = sender.window?.convertPoint(toScreen: buttonBottomRight) ?? .zero
        menu.popUp(positioning: nil, at: NSPoint(x: screenPoint.x - menu.size.width, y: screenPoint.y), in: nil)
    }

    @objc private func openPreferences() {
        (NSApp.delegate as? AppDelegate)?.showPreferences()
    }

    // MARK: - Notes Popover (`⌘L`)

    func toggleNotesPopover() {
        documentController.flushPendingSave()

        if let popover = notesPopover, popover.isShown {
            popover.performClose(nil)
            return
        }

        let controller = NotesListPopoverController(documentController: documentController)
        controller.onSelectNote = { [weak self] note in
            self?.selectNote(id: note.id)
        }
        controller.onCreateNote = { [weak self] in
            self?.createNewNote()
        }
        controller.onDeleteNote = { [weak self] note in
            self?.deleteNote(id: note.id)
        }

        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        popover.contentSize = NSSize(width: 310, height: 360)

        controller.onClose = { [weak popover] in
            popover?.performClose(nil)
        }

        self.notesPopoverController = controller
        self.notesPopover = popover

        if let anchor = notesButton, anchor.window != nil {
            popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        } else if let contentView = window?.contentView {
            let rect = NSRect(x: contentView.bounds.maxX - 40, y: contentView.bounds.maxY - 4, width: 1, height: 1)
            popover.show(relativeTo: rect, of: contentView, preferredEdge: .minY)
        }
    }

    func createNewNote() {
        cancelPendingAsyncEvaluation()
        documentController.flushPendingSave()
        _ = documentController.createNote(initialContent: "")
        engine.context.reset()
        calcTextView.string = ""
        calcTextView.documentVariables = []
        calcTextView.documentFunctions = []
        lineResults = []
        resultView.update(with: [], textView: calcTextView)
        totalBar.update(totalText: "")
        window?.makeFirstResponder(calcTextView)
    }

    /// Appends an expression onto a fresh line in the active note and evaluates it immediately.
    func appendExpression(_ expression: String) {
        let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let existing = calcTextView.string
        let updated: String
        if existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            updated = trimmed
        } else if existing.hasSuffix("\n") {
            updated = existing + trimmed
        } else {
            updated = existing + "\n" + trimmed
        }
        calcTextView.string = updated
        let end = NSRange(location: (updated as NSString).length, length: 0)
        calcTextView.setSelectedRange(end)
        calcTextView.scrollRangeToVisible(end)
        evaluateAndRefresh(updated, save: true)
    }

    /// Creates a new note initialized with `content` and evaluates it immediately.
    func openNoteWithContent(_ content: String) {
        cancelPendingAsyncEvaluation()
        documentController.flushPendingSave()
        _ = documentController.createNote(initialContent: content)
        calcTextView.string = content
        let end = NSRange(location: (content as NSString).length, length: 0)
        calcTextView.setSelectedRange(end)
        evaluateAndRefresh(content, save: false)
        window?.makeFirstResponder(calcTextView)
    }

    /// Opens an external or managed `.gauss` file URL in Gauss.
    /// If the file is already inside the active notes directory, selects it directly;
    /// otherwise creates a new note populated with the file's contents.
    @discardableResult
    func openGaussFile(at url: URL) -> Bool {
        if let managedID = documentController.noteIDIfManaged(fileURL: url) {
            selectNote(id: managedID)
            return true
        }
        guard let content = try? String(contentsOf: url, encoding: .utf8) else {
            return false
        }
        openNoteWithContent(content)
        return true
    }

    /// Smoothly reloads the currently active note when modified externally (e.g. via cloud sync).
    func reloadActiveNoteFromDisk() {
        guard let textView = calcTextView else { return }
        let diskContent = documentController.loadCurrent()
        guard diskContent != textView.string else { return }
        cancelPendingAsyncEvaluation()
        documentController.cancelPendingSave()
        let previousSelection = textView.selectedRange()
        textView.string = diskContent
        let maxLen = (diskContent as NSString).length
        let clampedLoc = min(previousSelection.location, maxLen)
        textView.setSelectedRange(NSRange(location: clampedLoc, length: 0))
        evaluateAndRefresh(diskContent, save: false)
    }

    func selectNote(id: String) {
        guard documentController.isValidNoteID(id) else { return }
        cancelPendingAsyncEvaluation()
        let content = documentController.loadNote(id: id)
        calcTextView.string = content
        evaluateAndRefresh(content, save: false)
        window?.makeFirstResponder(calcTextView)
    }

    func deleteNote(id: String) {
        let wasActive = (documentController.activeNoteID == id)
        documentController.deleteNote(id: id)
        if wasActive {
            cancelPendingAsyncEvaluation()
            let content = documentController.loadCurrent()
            calcTextView.string = content
            evaluateAndRefresh(content, save: false)
        }
    }

    // MARK: - Export

    @objc private func exportDocument() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "Gauss Calculation.txt"

        guard panel.runModal() == .OK, let url = panel.url else { return }

        let text = buildExportText()
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    @objc private func copyAllToClipboard() {
        let text = buildExportText()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        showCopyToast("All calculations copied")
    }

    private func buildExportText() -> String {
        let lines = calcTextView.string.components(separatedBy: "\n")
        var export = ""
        for (i, line) in lines.enumerated() {
            let result = i < lineResults.count ? lineResults[i].formatted : ""
            if result.isEmpty {
                export += line + "\n"
            } else {
                let padding = max(1, 40 - line.count)
                export += line + String(repeating: " ", count: padding) + result + "\n"
            }
        }
        return export
    }

    // MARK: - Text Changed Handler

    private func handleTextChanged(_ text: String) {
        let lineCount = text.reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
        if lineCount > Self.asyncEvaluationLineThreshold {
            evaluateLargeDocumentAsync(text, save: true)
        } else {
            evaluateAndRefresh(text, save: true)
        }
    }

    private func cancelPendingAsyncEvaluation() {
        asyncDebounceWorkItem?.cancel()
        asyncDebounceWorkItem = nil
        evaluationGeneration += 1
    }

    private func evaluateLargeDocumentAsync(_ text: String, save: Bool) {
        guard !isEvaluating else { return }
        if save {
            documentController.scheduleSave(content: text)
        }
        cancelPendingAsyncEvaluation()
        let generation = evaluationGeneration
        let snapshotFormatter = engine.formatter

        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let snapshot = self.engine.evaluateSnapshot(text, formatter: snapshotFormatter)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.evaluationGeneration == generation else { return }
                self.isEvaluating = true
                defer { self.isEvaluating = false }

                self.lineResults = snapshot.results
                self.calcTextView.documentVariables = snapshot.definedVariableNames
                self.calcTextView.documentFunctions = snapshot.definedFunctionNames
                self.resultView.update(with: snapshot.results, textView: self.calcTextView)
                self.totalBar.update(totalText: snapshot.formattedTotal)
                if let storage = self.calcTextView.textStorage {
                    self.syntaxHighlighter.apply(to: storage, results: snapshot.results)
                }
            }
        }
        asyncDebounceWorkItem = workItem
        evaluationQueue.asyncAfter(deadline: .now() + 0.06, execute: workItem)
    }

    private func evaluateAndRefresh(_ text: String, save: Bool) {
        guard !isEvaluating else { return } // prevent reentrancy from syntax highlighting
        cancelPendingAsyncEvaluation()
        isEvaluating = true
        defer { isEvaluating = false }

        if save {
            documentController.scheduleSave(content: text)
        }
        lineResults = engine.evaluateDocument(text)
        calcTextView.documentVariables = engine.definedVariableNames
        calcTextView.documentFunctions = engine.definedFunctionNames
        resultView.update(with: lineResults, textView: calcTextView)
        totalBar.update(totalText: engine.formatter.format(engine.documentTotal()))
        syntaxHighlighter.apply(to: calcTextView.textStorage!, results: lineResults)
    }

    // MARK: - Scroll Sync

    @objc private func scrollViewBoundsChanged(_ notification: Notification) {
        guard let clipView = notification.object as? NSClipView else { return }
        resultView.scrollOffset = clipView.bounds.origin
        resultView.needsDisplay = true
    }

    // MARK: - Public API

    /// Re-evaluates the current document text and refreshes ResultView, TotalBar,
    /// document variables, and syntax highlighting (e.g., after live currency rate updates).
    func reevaluateCurrentDocument() {
        guard let textView = calcTextView else { return }
        evaluateAndRefresh(textView.string, save: false)
    }

    /// Apply current Settings to the engine formatter and re-evaluate.
    func applySettings() {
        engine.formatter.maxDecimalPlaces = Settings.shared.precision
        engine.formatter.dateFormatString = Settings.shared.dateFormat
        totalBar.isHidden = !Settings.shared.showTotalBar
        resultView.customWidth = Settings.shared.resultPaneWidth

        let configuredFolder = Settings.shared.customNotesFolder
        if configuredFolder != appliedCustomNotesFolder {
            appliedCustomNotesFolder = configuredFolder
            let folderURL = configuredFolder.map { URL(fileURLWithPath: $0, isDirectory: true) }
            documentController.setCustomNotesFolder(folderURL)
            let loaded = documentController.loadCurrent()
            calcTextView.string = loaded
        }

        updateFont()
        reevaluateCurrentDocument()
    }

    /// Update font size in text view and result view.
    private func updateFont() {
        calcTextView.font = Theme.monoFont
        resultView.needsDisplay = true
    }

    // MARK: - Font Size Shortcuts (⌘+ / ⌘-)

    func increaseFontSize() {
        Settings.shared.fontSize += 1
    }

    func decreaseFontSize() {
        Settings.shared.fontSize -= 1
    }

    func clearDocument() {
        cancelPendingAsyncEvaluation()
        _ = documentController.archiveAndClear()
        engine.context.reset()
        calcTextView.string = ""
        calcTextView.documentVariables = []
        calcTextView.documentFunctions = []
        lineResults = []
        resultView.update(with: [], textView: calcTextView)
        totalBar.update(totalText: "")
    }

    /// Copy the result of the current line to the clipboard (dual-format: display + parsable).
    func copyCurrentResult() {
        guard let textView = calcTextView else { return }

        let selectedRange = textView.selectedRange()
        let text = textView.string as NSString
        let lineRange = text.lineRange(for: NSRange(location: selectedRange.location, length: 0))
        var lineIndex = 0
        var offset = 0
        while offset < lineRange.location {
            let range = text.lineRange(for: NSRange(location: offset, length: 0))
            offset = NSMaxRange(range)
            lineIndex += 1
        }

        guard lineIndex < lineResults.count else { return }
        let result = lineResults[lineIndex]
        guard !result.formatted.isEmpty else { return }

        let parsable = result.parsableString.isEmpty ? result.formatted : result.parsableString
        NSPasteboard.general.clearContents()
        NSPasteboard.general.declareTypes([.string, .gaussValue], owner: nil)
        NSPasteboard.general.setString(result.formatted, forType: .string)
        NSPasteboard.general.setString(parsable, forType: .gaussValue)
        showCopyToast(result.formatted)
    }

    private func showCopyToast(_ text: String) {
        guard let window = window, let contentView = window.contentView else { return }
        ToastView.show(in: contentView, message: "Copied: \(text)")
    }

    // MARK: - Keyboard Shortcuts

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains([.shift, .command]),
           event.charactersIgnoringModifiers == "c" {
            copyCurrentResult()
            return
        }
        super.keyDown(with: event)
    }
}

// MARK: - NSWindowDelegate

extension CalculatorWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        documentController.flushPendingSave()
        window?.orderOut(nil)
    }

    func windowDidMove(_ notification: Notification) {
        saveFrame()
    }

    func windowDidResize(_ notification: Notification) {
        saveFrame()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.resultView.update(with: self.lineResults, textView: self.calcTextView)
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        documentController.flushPendingSave()
        sender.orderOut(nil)
        return false
    }
}

// MARK: - DividerDragView

/// Transparent hit-target strip centered on the vertical divider between the input editor
/// and result column. Supports dragging to resize the result pane and double-clicking to
/// reset back to adaptive width.
private final class DividerDragView: NSView {
    var onDrag: ((NSPoint) -> Void)?
    var onDragEnd: (() -> Void)?
    var onDoubleClick: (() -> Void)?

    private var isDragging = false

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }
        isDragging = true
        NSCursor.resizeLeftRight.push()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        onDrag?(event.locationInWindow)
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false
        NSCursor.pop()
        onDragEnd?()
    }
}
