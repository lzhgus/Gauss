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
}
