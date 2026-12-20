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
}
