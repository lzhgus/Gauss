import XCTest
import GaussEngine
@testable import Gauss

final class AppTests: XCTestCase {

    func testGhostShownWhenTextFollowsCursorOnSameLine() {
        let text = "1 Braz in US dollar" as NSString
        let cursor = ("1 Braz" as NSString).length
        XCTAssertTrue(CalcTextView.shouldShowGhost(in: text, cursorPos: cursor))
    }

    func testGhostShownAtEndOfLine() {
        let text = "1 Braz" as NSString
        XCTAssertTrue(CalcTextView.shouldShowGhost(in: text, cursorPos: text.length))
    }

    func testGhostShownBeforeNewline() {
        let text = "1 Braz\n2 + 2" as NSString
        let cursor = ("1 Braz" as NSString).length
        XCTAssertTrue(CalcTextView.shouldShowGhost(in: text, cursorPos: cursor))
    }

    func testGhostShownWhenOnlyTrailingWhitespace() {
        let text = "1 Braz  " as NSString
        let cursor = ("1 Braz" as NSString).length
        XCTAssertTrue(CalcTextView.shouldShowGhost(in: text, cursorPos: cursor))
    }

    func testGhostHiddenInMiddleOfWord() {
        let text = "Brazilian" as NSString
        XCTAssertFalse(CalcTextView.shouldShowGhost(in: text, cursorPos: 4))
    }

    func testGhostHiddenAtStart() {
        XCTAssertFalse(CalcTextView.shouldShowGhost(in: "Braz", cursorPos: 0))
    }

    func testFreshLineNotAddedToEmptyDocument() {
        XCTAssertFalse(CalculatorWindowController.needsFreshLine(""))
    }

    func testFreshLineAddedAfterExpression() {
        XCTAssertTrue(CalculatorWindowController.needsFreshLine("2 + 2"))
    }

    func testFreshLineNotAddedAfterTrailingNewline() {
        XCTAssertFalse(CalculatorWindowController.needsFreshLine("2 + 2\n"))
    }

    func testFreshLineAddedWhenLastLineHasOnlySpaces() {
        XCTAssertTrue(CalculatorWindowController.needsFreshLine("2 + 2\n  "))
    }

    func testPreferencesWindowFitsAllControlsWithoutClipping() {
        let controller = PreferencesWindowController()
        guard let contentView = controller.window?.contentView else {
            return XCTFail("Preferences window should have a contentView")
        }
        contentView.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(
            contentView.frame.height,
            contentView.fittingSize.height,
            "Preferences window content height must fit all controls"
        )
    }

    func testTotalBarMountedUpdatedCopiedAndToggledBySetting() throws {
        let originalShowTotalBar = Settings.shared.showTotalBar
        defer { Settings.shared.showTotalBar = originalShowTotalBar }

        Settings.shared.showTotalBar = true
        let engine = try GaussEngine()
        let controller = CalculatorWindowController(engine: engine)

        XCTAssertNotNil(controller.totalBar.superview, "TotalBar must be mounted in the window view hierarchy")
        XCTAssertFalse(controller.totalBar.isHidden)

        controller.calcTextView.string = "10\n20\n30"
        controller.reevaluateCurrentDocument()
        XCTAssertEqual(controller.totalBar.currentTotalText, "60")

        var copiedText: String?
        controller.totalBar.onTotalCopied = { copiedText = $0 }
        XCTAssertTrue(controller.totalBar.copyTotalToPasteboard())
        XCTAssertEqual(copiedText, "60")
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "60")

        Settings.shared.showTotalBar = false
        controller.applySettings()
        XCTAssertTrue(controller.totalBar.isHidden)

        Settings.shared.showTotalBar = true
        controller.applySettings()
        XCTAssertFalse(controller.totalBar.isHidden)
    }

    func testReevaluateCurrentDocumentUpdatesAfterCurrencyRateChange() throws {
        let engine = try GaussEngine()
        engine.currencyConverter.updateRates(["USD": 1.0, "EUR": 0.5])
        let controller = CalculatorWindowController(engine: engine)

        controller.calcTextView.string = "10 eur in usd"
        controller.reevaluateCurrentDocument()
        XCTAssertEqual(controller.totalBar.currentTotalText, "$20")

        engine.currencyConverter.updateRates(["USD": 1.0, "EUR": 1.0])
        controller.reevaluateCurrentDocument()
        XCTAssertEqual(controller.totalBar.currentTotalText, "$10")
    }

    func testDocumentVariablesSyncedForGhostCompletion() throws {
        let engine = try GaussEngine()
        let controller = CalculatorWindowController(engine: engine)

        controller.calcTextView.string = "myBudget = $500\nmy"
        controller.reevaluateCurrentDocument()

        XCTAssertEqual(controller.calcTextView.documentVariables, ["myBudget"])
        let suggestions = engine.completionProvider.completions(
            for: "my",
            variables: controller.calcTextView.documentVariables,
            limit: 1
        )
        XCTAssertEqual(suggestions, ["myBudget"])
    }

    func testSurroundSelectionWithParenthesesAndUndo() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let textView = CalcTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        window.contentView?.addSubview(textView)

        textView.string = "1 + 2 + 3"

        // Empty selection should not modify text
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertFalse(textView.surroundSelectionWithParentheses())
        XCTAssertEqual(textView.string, "1 + 2 + 3")

        // Non-empty selection wraps with parentheses and keeps inner text selected
        textView.setSelectedRange(NSRange(location: 0, length: 5))
        XCTAssertTrue(textView.surroundSelectionWithParentheses())
        XCTAssertEqual(textView.string, "(1 + 2) + 3")
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 1, length: 5))

        // Undo restores the original text
        XCTAssertTrue(textView.undoManager?.canUndo ?? false)
        textView.undoManager?.undo()
        XCTAssertEqual(textView.string, "1 + 2 + 3")
    }

    func testResultViewClickHighlightAndCopy() throws {
        let engine = try GaussEngine()
        let controller = CalculatorWindowController(engine: engine)

        controller.calcTextView.string = "40 + 2"
        controller.reevaluateCurrentDocument()

        var copied: String?
        controller.resultView.onResultCopied = { copied = $0 }
        controller.resultView.triggerCopy(atLine: 0)

        XCTAssertEqual(copied, "42")
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "42")
        XCTAssertEqual(controller.resultView.clickedLine, 0)

        let clearedExpectation = expectation(description: "clickedLine resets after 150ms")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            if controller.resultView.clickedLine == nil {
                clearedExpectation.fulfill()
            }
        }
        wait(for: [clearedExpectation], timeout: 1.0)
    }

    // MARK: - P1 App Tests

    func testSyntaxHighlighterAppliesExactSpannedColors() throws {
        let engine = try GaussEngine()
        let line = "房租: 100 \"🏠\" + 5 km in m"
        let results = engine.evaluateDocument(line)
        let storage = NSTextStorage(string: line)

        let highlighter = SyntaxHighlighter()
        highlighter.apply(to: storage, results: results)

        let nsLine = line as NSString
        let kmRange = nsLine.range(of: "km")
        let inRange = nsLine.range(of: "in")
        let numRange = nsLine.range(of: "100")

        XCTAssertEqual(storage.attribute(.foregroundColor, at: kmRange.location, effectiveRange: nil) as? NSColor, Theme.unitColor)
        XCTAssertEqual(storage.attribute(.foregroundColor, at: inRange.location, effectiveRange: nil) as? NSColor, Theme.keywordColor)
        XCTAssertEqual(storage.attribute(.foregroundColor, at: numRange.location, effectiveRange: nil) as? NSColor, Theme.numberColor)
    }

    func testDocumentControllerMigrationAndMultiNoteCRUD() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("GaussP1Test-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tempDir) }

        let legacyHistory = tempDir.appendingPathComponent("history")
        try fm.createDirectory(at: legacyHistory, withIntermediateDirectories: true)
        try "# Old Budget\n100 + 200".write(to: legacyHistory.appendingPathComponent("2026-01-01-000000.gauss"), atomically: true, encoding: .utf8)
        try "# Current\n42 * 2".write(to: tempDir.appendingPathComponent("current.gauss"), atomically: true, encoding: .utf8)

        let controller = DocumentController(baseDirectory: tempDir)
        let notes = controller.listNotes()
        XCTAssertEqual(notes.count, 2)
        XCTAssertTrue(controller.loadCurrent().contains("42 * 2"))

        // Search
        let matched = controller.searchNotes(query: "Budget")
        XCTAssertEqual(matched.count, 1)
        XCTAssertEqual(matched[0].title, "Old Budget")

        // Create & save new note
        let created = controller.createNote()
        controller.save(content: "# Trip\n500 usd in eur", for: created.id)
        XCTAssertEqual(controller.listNotes().count, 3)

        // Delete created note
        controller.deleteNote(id: created.id)
        XCTAssertEqual(controller.listNotes().count, 2)
    }

    func testDualStatePasteboardPrefersParsableValue() throws {
        let engine = try GaussEngine()
        let controller = CalculatorWindowController(engine: engine)
        controller.calcTextView.string = "10 / 3"
        controller.reevaluateCurrentDocument()

        controller.resultView.triggerCopy(atLine: 0)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "3.33")
        let parsable = NSPasteboard.general.string(forType: .gaussValue)
        XCTAssertNotNil(parsable)
        XCTAssertTrue(parsable?.hasPrefix("3.3333") ?? false)

        // Paste into a fresh CalcTextView should insert lossless parsable value
        let textView = CalcTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 100))
        textView.string = ""
        textView.paste(nil)
        XCTAssertTrue(textView.string.hasPrefix("3.3333"))
    }

    // MARK: - P2 App Tests

    func testEvaluateExpressionIntentSingleAndMultiLine() throws {
        XCTAssertFalse(EvaluateExpressionIntent.openAppWhenRun)

        let single = try EvaluateExpressionIntent.evaluate("0.1 + 0.2", precision: 2)
        XCTAssertEqual(single, "0.3")

        let multiLast = try EvaluateExpressionIntent.evaluate(
            "price = $100\ntax(x) = x * 1.08\ntax(price)",
            returnAllLines: false,
            precision: 2
        )
        XCTAssertEqual(multiLast, "$108")

        let multiAll = try EvaluateExpressionIntent.evaluate(
            "10 + 5\n20 * 2",
            returnAllLines: true,
            precision: 2
        )
        XCTAssertEqual(multiAll, "15\n40")
    }

    func testGaussURLSchemeAndFileParsingAndHandling() throws {
        let evalURL = URL(string: "gauss://eval?q=0.1%20%2B%200.2")!
        XCTAssertEqual(AppDelegate.parseIncomingURL(evalURL), .evaluate("0.1 + 0.2"))

        let openURL = URL(string: "gauss://open?text=100%20usd%20in%20cny")!
        XCTAssertEqual(AppDelegate.parseIncomingURL(openURL), .openText("100 usd in cny"))

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("GaussURLTest-\(UUID().uuidString)")
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let gaussFile = tempDir.appendingPathComponent("trip.gauss")
        try "20 + 22".write(to: gaussFile, atomically: true, encoding: .utf8)
        XCTAssertEqual(AppDelegate.parseIncomingURL(gaussFile), .openFile(gaussFile))

        let nonGaussFile = tempDir.appendingPathComponent("notes.txt")
        XCTAssertNil(AppDelegate.parseIncomingURL(nonGaussFile))

        // Apply URLs to a CalculatorWindowController backed by an isolated temp directory
        let engine = try GaussEngine()
        let docController = DocumentController(baseDirectory: tempDir.appendingPathComponent("store"))
        defer { docController.stopFilePresenter() }
        let windowController = CalculatorWindowController(engine: engine, documentController: docController)

        XCTAssertTrue(AppDelegate.applyIncomingURL(evalURL, to: windowController))
        XCTAssertEqual(windowController.calcTextView.string, "0.1 + 0.2")
        XCTAssertEqual(windowController.totalBar.currentTotalText, "0.3")

        XCTAssertTrue(AppDelegate.applyIncomingURL(gaussFile, to: windowController))
        XCTAssertEqual(windowController.calcTextView.string, "20 + 22")
        XCTAssertEqual(windowController.totalBar.currentTotalText, "42")
    }

    func testCustomSyncFolderSwitchAndFilePresenterCleanup() throws {
        let fm = FileManager.default
        let rootDir = fm.temporaryDirectory.appendingPathComponent("GaussSyncTest-\(UUID().uuidString)")
        let syncDir = rootDir.appendingPathComponent("SyncedVault")
        try fm.createDirectory(at: syncDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: rootDir) }

        let externalNote = syncDir.appendingPathComponent("external.gauss")
        try "# Synced\n50 + 50".write(to: externalNote, atomically: true, encoding: .utf8)

        let docController = DocumentController(baseDirectory: rootDir.appendingPathComponent("default"))
        XCTAssertTrue(docController.isFilePresenterActive)
        XCTAssertNil(docController.customNotesFolderURL)

        // Switch to custom sync folder
        docController.setCustomNotesFolder(syncDir)
        XCTAssertEqual(docController.customNotesFolderURL?.standardizedFileURL, syncDir.standardizedFileURL)
        XCTAssertTrue(docController.isFilePresenterActive)
        XCTAssertTrue(docController.loadCurrent().contains("50 + 50"))

        // Reset back to default folder
        docController.setCustomNotesFolder(nil)
        XCTAssertNil(docController.customNotesFolderURL)
        XCTAssertTrue(docController.isFilePresenterActive)

        // Clean presenter removal
        docController.stopFilePresenter()
        XCTAssertFalse(docController.isFilePresenterActive)
    }

    func testCalculatorLayoutManagerMountedAndFiresUpdateCallback() throws {
        let engine = try GaussEngine()
        let controller = CalculatorWindowController(engine: engine)
        defer { controller.documentController.stopFilePresenter() }

        XCTAssertTrue(
            controller.calcTextView.layoutManager is CalculatorLayoutManager,
            "CalcTextView must mount CalculatorLayoutManager"
        )
        guard let calcLM = controller.calcTextView.calculatorLayoutManager else {
            return XCTFail("calculatorLayoutManager should be non-nil")
        }

        let callbackFired = expectation(description: "CalculatorLayoutManager fires throttled onLayoutDidUpdate")
        var didFulfill = false
        calcLM.onLayoutDidUpdate = {
            if !didFulfill {
                didFulfill = true
                callbackFired.fulfill()
            }
        }

        controller.calcTextView.string = "1 + 1\n2 + 2\n3 + 3"
        controller.calcTextView.layoutManager?.ensureLayout(for: controller.calcTextView.textContainer!)
        wait(for: [callbackFired], timeout: 1.0)
    }

    // MARK: - PR #20 Must-Fix Regression Tests

    func testAsyncEvaluationCancelledOnCreateNewNoteAndClearDocument() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("GaussAsyncRaceTest-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tempDir) }

        let engine = try GaussEngine()
        let docController = DocumentController(baseDirectory: tempDir)
        defer { docController.stopFilePresenter() }
        let controller = CalculatorWindowController(engine: engine, documentController: docController)

        let largeDoc = (["staleVar = 999"] + (1...95).map { "\($0)" }).joined(separator: "\n")

        // 1. Trigger async evaluation (>80 lines), then immediately switch via createNewNote()
        controller.calcTextView.string = largeDoc
        controller.calcTextView.didChangeText()
        controller.createNewNote()

        let settledAfterNew = expectation(description: "Stale async evaluation must not populate new note")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            XCTAssertEqual(controller.calcTextView.string, "")
            XCTAssertEqual(controller.totalBar.currentTotalText, "")
            XCTAssertTrue(controller.calcTextView.documentVariables.isEmpty)
            settledAfterNew.fulfill()
        }
        wait(for: [settledAfterNew], timeout: 1.0)

        // 2. Trigger async evaluation (>80 lines), then immediately clearDocument()
        controller.calcTextView.string = largeDoc
        controller.calcTextView.didChangeText()
        controller.clearDocument()

        let settledAfterClear = expectation(description: "Stale async evaluation must not populate cleared note")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            XCTAssertEqual(controller.calcTextView.string, "")
            XCTAssertEqual(controller.totalBar.currentTotalText, "")
            XCTAssertTrue(controller.calcTextView.documentVariables.isEmpty)
            settledAfterClear.fulfill()
        }
        wait(for: [settledAfterClear], timeout: 1.0)
    }

    func testFilePresenterSuppressesSelfEchoAndProtectsUnsavedEdits() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("GaussFilePresenterTest-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tempDir) }

        let docController = DocumentController(baseDirectory: tempDir)
        defer { docController.stopFilePresenter() }
        let note = docController.createNote(initialContent: "10 + 20")
        _ = docController.loadCurrent()

        var externalCallbacks = 0
        docController.onExternalChange = { externalCallbacks += 1 }

        // 1. Directory-level notification (changedURL == nil) when disk matches loaded content must be suppressed
        docController.handleFilePresenterNotification(at: nil)
        let echoWait = expectation(description: "Self/unchanged echo suppressed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            XCTAssertEqual(externalCallbacks, 0, "Unchanged disk content must not trigger external reload")
            echoWait.fulfill()
        }
        wait(for: [echoWait], timeout: 1.0)

        // 2. Unsaved pending debounced edit must not be overwritten by external presenter notification
        docController.scheduleSave(content: "unsaved typing 1 + 2")
        try "99 + 1".write(to: note.url, atomically: true, encoding: .utf8)
        docController.handleFilePresenterNotification(at: note.url)
        let pendingWait = expectation(description: "Pending save protects in-flight user edits")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            XCTAssertEqual(externalCallbacks, 0, "External notification must not fire while pendingSave is active")
            pendingWait.fulfill()
        }
        wait(for: [pendingWait], timeout: 1.0)

        // 3. Once pending save is cleared and disk genuinely differs, external change triggers callback
        docController.cancelPendingSave()
        try "500 + 500".write(to: note.url, atomically: true, encoding: .utf8)
        docController.handleFilePresenterNotification(at: note.url)
        let realExternalWait = expectation(description: "Genuine external edit triggers callback")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            XCTAssertEqual(externalCallbacks, 1)
            realExternalWait.fulfill()
        }
        wait(for: [realExternalWait], timeout: 1.0)

        // 4. reloadActiveNoteFromDisk cancels stale pendingSave so old timer cannot overwrite disk later
        let engine = try GaussEngine()
        let windowController = CalculatorWindowController(engine: engine, documentController: docController)
        docController.scheduleSave(content: "stale debounce text")
        try "777 + 223".write(to: note.url, atomically: true, encoding: .utf8)
        windowController.reloadActiveNoteFromDisk()
        XCTAssertEqual(windowController.calcTextView.string, "777 + 223")

        let afterTimerWindow = expectation(description: "Cancelled saveTimer must not overwrite accepted external content")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
            let diskNow = (try? String(contentsOf: note.url, encoding: .utf8)) ?? ""
            XCTAssertEqual(diskNow, "777 + 223")
            afterTimerWindow.fulfill()
        }
        wait(for: [afterTimerWindow], timeout: 1.5)
    }

    func testActiveNotePathTraversalProtection() throws {
        let fm = FileManager.default
        let rootDir = fm.temporaryDirectory.appendingPathComponent("GaussTraversalTest-\(UUID().uuidString)")
        let baseDir = rootDir.appendingPathComponent("AppSupport")
        let notesDir = baseDir.appendingPathComponent("notes")
        try fm.createDirectory(at: notesDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: rootDir) }

        // Place a sentinel file outside notesDir and poison .active_note with a traversal payload
        let outsideFile = baseDir.appendingPathComponent("outside.gauss")
        try "SECRET_OUTSIDE".write(to: outsideFile, atomically: true, encoding: .utf8)
        try "../outside".write(to: notesDir.appendingPathComponent(".active_note"), atomically: true, encoding: .utf8)
        try "v1".write(to: notesDir.appendingPathComponent(".migrated_v1"), atomically: true, encoding: .utf8)

        let controller = DocumentController(baseDirectory: baseDir)
        defer { controller.stopFilePresenter() }

        // Invalid IDs rejected by validator
        for badID in ["", ".", "..", ".hidden", "../outside", "a/b", "a\\b", "bad\0id"] {
            XCTAssertFalse(controller.isValidNoteID(badID), "Expected '\(badID)' to be rejected")
        }
        XCTAssertTrue(controller.isValidNoteID(UUID().uuidString))

        // Initialization must recover safely to a valid note inside notesDir
        XCTAssertTrue(controller.isValidNoteID(controller.activeNoteID))
        XCTAssertNotEqual(controller.loadCurrent(), "SECRET_OUTSIDE")

        // Traversal attempts through loadNote / save / deleteNote must all be blocked
        let activeBefore = controller.activeNoteID
        XCTAssertEqual(controller.loadNote(id: "../outside"), "")
        XCTAssertEqual(controller.activeNoteID, activeBefore)

        controller.save(content: "OVERWRITTEN", for: "../outside")
        XCTAssertEqual(try String(contentsOf: outsideFile, encoding: .utf8), "SECRET_OUTSIDE")

        controller.deleteNote(id: "../outside")
        XCTAssertTrue(fm.fileExists(atPath: outsideFile.path))
        XCTAssertEqual(try String(contentsOf: outsideFile, encoding: .utf8), "SECRET_OUTSIDE")
    }

    func testCalcTextViewGhostSuggestionSafeWithEmojiAndUnicode() throws {
        let engine = try GaussEngine()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let textView = CalcTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        textView.completionProvider = engine.completionProvider
        window.contentView?.addSubview(textView)

        // Cursor immediately after Emoji UTF-16 surrogate pair must not crash updateGhostSuggestion
        let emojiText = "🏠🍎"
        textView.string = emojiText
        textView.setSelectedRange(NSRange(location: (emojiText as NSString).length, length: 0))
        textView.didChangeText()

        // Partial word directly following an Emoji must also work safely
        let mixedText = "🚀sq"
        textView.string = mixedText
        textView.setSelectedRange(NSRange(location: (mixedText as NSString).length, length: 0))
        textView.didChangeText()
        XCTAssertEqual(textView.string, mixedText)
    }
}
