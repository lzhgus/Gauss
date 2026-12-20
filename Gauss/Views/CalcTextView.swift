import Cocoa
import GaussEngine

/// Push-based `NSLayoutManager` subclass that throttles layout-change callbacks
/// (soft wraps, window resizes, font updates) so `ResultView` stays pixel-aligned
/// with every logical line without polling.
final class CalculatorLayoutManager: NSLayoutManager {
    /// Throttled callback fired on the main queue after layout geometry changes.
    var onLayoutDidUpdate: (() -> Void)?

    private var layoutUpdateScheduled = false

    override func processEditing(
        for textStorage: NSTextStorage,
        edited editMask: NSTextStorageEditActions,
        range newCharRange: NSRange,
        changeInLength delta: Int,
        invalidatedRange invalidatedCharRange: NSRange
    ) {
        super.processEditing(
            for: textStorage,
            edited: editMask,
            range: newCharRange,
            changeInLength: delta,
            invalidatedRange: invalidatedCharRange
        )
        scheduleLayoutUpdateNotification()
    }

    override func setLineFragmentRect(
        _ fragmentRect: NSRect,
        forGlyphRange glyphRange: NSRange,
        usedRect: NSRect
    ) {
        super.setLineFragmentRect(fragmentRect, forGlyphRange: glyphRange, usedRect: usedRect)
        scheduleLayoutUpdateNotification()
    }

    private func scheduleLayoutUpdateNotification() {
        guard onLayoutDidUpdate != nil, !layoutUpdateScheduled else { return }
        layoutUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.layoutUpdateScheduled = false
            self.onLayoutDidUpdate?()
        }
    }
}

/// Custom text view for the calculator input area.
/// Monospace font, transparent background, notifies delegate on text changes.
/// Features inline ghost-text completion (like zsh-autosuggestions).
final class CalcTextView: NSTextView {

    /// Called whenever the text content changes.
    var onTextChanged: ((String) -> Void)?

    /// Completion provider from GaussEngine (set by CalculatorWindowController).
    var completionProvider: CompletionProvider?

    /// Variable names currently defined in the active document for ghost completion.
    var documentVariables: [String] = []

    /// Inline function names currently defined in the active document for ghost completion.
    var documentFunctions: [String] = []

    /// Push-based layout manager mounted on this text view.
    private(set) var calculatorLayoutManager: CalculatorLayoutManager?

    // MARK: - Ghost Completion State

    /// The current ghost suggestion (nil if none).
    private var ghostSuggestion: String?
    /// The range of the partial word being completed.
    private var ghostWordRange: NSRange?
    /// TextKit stack for drawing ghost overlay with the same metrics as the editor.
    private var ghostTextStorage: NSTextStorage?
    private var ghostDrawOrigin: CGPoint = .zero
    /// Whether we're currently accepting a ghost (to avoid re-triggering).
    private var isAcceptingGhost = false

    // MARK: - Init

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        commonInit()
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        font = Theme.monoFont
        textColor = Theme.textPrimary
        backgroundColor = .clear
        drawsBackground = false
        isRichText = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        allowsUndo = true
        usesFindBar = true

        // Insets for comfortable reading
        textContainerInset = NSSize(width: 8, height: 8)

        // Make the text container track the width
        textContainer?.widthTracksTextView = true
        textContainer?.containerSize = NSSize(
            width: 0,
            height: CGFloat.greatestFiniteMagnitude
        )

        // Mount push-based CalculatorLayoutManager for reactive line alignment
        if let existing = layoutManager as? CalculatorLayoutManager {
            calculatorLayoutManager = existing
        } else if let container = textContainer {
            let customLM = CalculatorLayoutManager()
            container.replaceLayoutManager(customLM)
            calculatorLayoutManager = customLM
        }

        // Accessibility
        setAccessibilityLabel("Calculator Input")
        setAccessibilityIdentifier("calcTextView")
    }

    // MARK: - Text Change Notification

    override func didChangeText() {
        super.didChangeText()
        onTextChanged?(string)

        if !isAcceptingGhost {
            updateGhostSuggestion()
        }
    }

    /// The ghost hides the rest of the line and redraws it shifted, so it must
    /// go away as soon as the caret leaves the spot it was computed for.
    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        if let wordRange = ghostWordRange,
           selectedRange() != NSRange(location: NSMaxRange(wordRange), length: 0) {
            clearGhost()
        }
    }

    // MARK: - Ghost Text Logic

    private func updateGhostSuggestion() {
        // Clear existing ghost
        clearGhost()

        guard let provider = completionProvider else { return }

        let cursorPos = selectedRange().location
        let text = string as NSString
        let totalLength = text.length
        guard cursorPos > 0, cursorPos <= totalLength else { return }
        guard Self.shouldShowGhost(in: text, cursorPos: cursorPos) else { return }

        // Find the start of the current word
        var wordStart = cursorPos
        while wordStart > 0 {
            let charIndex = wordStart - 1
            let codeUnit = text.character(at: charIndex)
            // Stop at line boundaries or UTF-16 surrogates (e.g. Emoji)
            if codeUnit == 0x0A { break }
            guard let scalar = UnicodeScalar(codeUnit) else { break }
            let ch = Character(scalar)
            if ch.isLetter || ch.isNumber { wordStart -= 1 } else { break }
        }

        let partialRange = NSRange(location: wordStart, length: cursorPos - wordStart)
        let partial = text.substring(with: partialRange)
        guard partial.count >= 2 else { return }

        // Get the best completion (prioritizing variables & functions defined in the current document)
        let suggestions = provider.completions(
            for: partial,
            variables: documentVariables,
            functions: documentFunctions,
            limit: 1
        )
        guard let best = suggestions.first else { return }

        // The ghost shows only the remaining characters
        let remaining = String(best.dropFirst(partial.count))
        guard !remaining.isEmpty else { return }

        ghostSuggestion = remaining
        ghostWordRange = partialRange
        showGhostText(remaining, atCursorPosition: cursorPos)
    }

    static func shouldShowGhost(in text: NSString, cursorPos: Int) -> Bool {
        let totalLength = text.length
        guard cursorPos > 0, cursorPos <= totalLength else { return false }
        if cursorPos < totalLength {
            let unichar = text.character(at: cursorPos)
            if let scalar = UnicodeScalar(unichar) {
                let ch = Character(scalar)
                if ch.isLetter || ch.isNumber { return false }
            }
        }
        return true
    }

    private func ghostAttributes(at pos: Int) -> [NSAttributedString.Key: Any] {
        let length = (string as NSString).length
        let idx = min(max(0, pos - 1), max(0, length - 1))
        var attrs: [NSAttributedString.Key: Any]
        if length > 0, let storage = textStorage {
            attrs = storage.attributes(at: idx, effectiveRange: nil)
        } else {
            attrs = typingAttributes
        }
        attrs[.foregroundColor] = NSColor.tertiaryLabelColor
        if attrs[.font] == nil {
            attrs[.font] = font ?? Theme.monoFont
        }
        return attrs
    }

    private func computeGhostDrawOrigin(atCharacter pos: Int, layoutManager: NSLayoutManager, textContainer: NSTextContainer) -> CGPoint {
        let origin = textContainerOrigin
        let ns = string as NSString
        let glyphCount = layoutManager.numberOfGlyphs
        guard glyphCount > 0, ns.length > 0 else { return origin }

        if pos >= ns.length {
            let lastGlyph = layoutManager.glyphIndexForCharacter(at: ns.length - 1)
            var fragmentRange = NSRange()
            let lineRect = layoutManager.lineFragmentRect(forGlyphAt: lastGlyph, effectiveRange: &fragmentRange)
            let lastRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: lastGlyph, length: 1), in: textContainer)
            return CGPoint(x: origin.x + lastRect.maxX, y: origin.y + lineRect.origin.y)
        }

        let glyphIndex = min(layoutManager.glyphIndexForCharacter(at: pos), glyphCount - 1)
        var fragmentRange = NSRange()
        let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: &fragmentRange)
        let location = layoutManager.location(forGlyphAt: glyphIndex)
        return CGPoint(x: origin.x + lineRect.origin.x + location.x, y: origin.y + lineRect.origin.y)
    }

    private func showGhostText(_ text: String, atCursorPosition pos: Int) {
        guard let layoutManager = layoutManager,
              let textContainer = textContainer,
              let storage = textStorage else { return }

        let overlay = NSMutableAttributedString(string: text, attributes: ghostAttributes(at: pos))

        let glyphCount = layoutManager.numberOfGlyphs
        if glyphCount > 0 {
            let glyphIndex = min(layoutManager.glyphIndexForCharacter(at: min(pos, max(0, (string as NSString).length - 1))), glyphCount - 1)
            var fragmentRange = NSRange()
            layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: &fragmentRange)
            let ns = string as NSString
            let visualChars = layoutManager.characterRange(forGlyphRange: fragmentRange, actualGlyphRange: nil)
            let restEnd = min(NSMaxRange(visualChars), ns.length)
            let restRange = NSRange(location: pos, length: max(0, restEnd - pos))
            if restRange.length > 0 {
                layoutManager.addTemporaryAttribute(.foregroundColor, value: NSColor.clear, forCharacterRange: restRange)
                overlay.append(storage.attributedSubstring(from: restRange))
            }
        }

        let ghostStorage = NSTextStorage(attributedString: overlay)
        let ghostLayout = NSLayoutManager()
        let ghostContainer = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        ghostContainer.lineFragmentPadding = 0
        ghostContainer.maximumNumberOfLines = 1
        ghostLayout.addTextContainer(ghostContainer)
        ghostStorage.addLayoutManager(ghostLayout)
        ghostLayout.ensureLayout(for: ghostContainer)

        ghostTextStorage = ghostStorage
        ghostDrawOrigin = computeGhostDrawOrigin(atCharacter: pos, layoutManager: layoutManager, textContainer: textContainer)
        needsDisplay = true
    }

    private func clearGhost() {
        if let layoutManager = layoutManager {
            let len = (string as NSString).length
            if len > 0 {
                layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: len))
            }
        }
        ghostTextStorage = nil
        ghostSuggestion = nil
        ghostWordRange = nil
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let storage = ghostTextStorage,
              let lm = storage.layoutManagers.first,
              let tc = lm.textContainers.first else { return }
        let range = lm.glyphRange(for: tc)
        lm.drawGlyphs(forGlyphRange: range, at: ghostDrawOrigin)
    }

    /// Accept the current ghost suggestion by pressing Tab.
    private func acceptGhost() {
        guard let suggestion = ghostSuggestion else { return }
        let cursorPos = selectedRange().location

        isAcceptingGhost = true
        defer { isAcceptingGhost = false }

        // Insert the ghost text at cursor
        let insertRange = NSRange(location: cursorPos, length: 0)
        if shouldChangeText(in: insertRange, replacementString: suggestion) {
            textStorage?.replaceCharacters(in: insertRange, with: suggestion)
            didChangeText()
            setSelectedRange(NSRange(location: cursorPos + (suggestion as NSString).length, length: 0))
        }

        clearGhost()
    }

    // MARK: - Surround with Parentheses

    /// Wraps the current non-empty selection in `(...)`, keeping the inner text selected
    /// and routing through `shouldChangeText` / `didChangeText` for full Undo support.
    @discardableResult
    func surroundSelectionWithParentheses() -> Bool {
        let range = selectedRange()
        guard range.length > 0, let storage = textStorage else { return false }
        let fullNS = storage.string as NSString
        guard NSMaxRange(range) <= fullNS.length else { return false }

        let selectedText = fullNS.substring(with: range)
        let wrapped = "(\(selectedText))"

        clearGhost()
        guard shouldChangeText(in: range, replacementString: wrapped) else { return false }
        storage.replaceCharacters(in: range, with: wrapped)
        didChangeText()
        setSelectedRange(NSRange(location: range.location + 1, length: range.length))
        return true
    }

    // MARK: - Dual-Format Paste

    override func paste(_ sender: Any?) {
        if let gaussVal = NSPasteboard.general.string(forType: .gaussValue), !gaussVal.isEmpty {
            clearGhost()
            insertText(gaussVal, replacementRange: selectedRange())
            return
        }
        super.paste(sender)
    }

    // MARK: - Key Handling

    override func keyDown(with event: NSEvent) {
        // Surround non-empty selection with parentheses when typing '('
        if !event.modifierFlags.contains(.command),
           !event.modifierFlags.contains(.control),
           event.characters == "(",
           selectedRange().length > 0,
           surroundSelectionWithParentheses() {
            return
        }

        // Tab accepts ghost suggestion
        if event.keyCode == 48 /* Tab */ && ghostSuggestion != nil {
            acceptGhost()
            return
        }

        // Escape clears ghost
        if event.keyCode == 53 /* Escape */ && ghostSuggestion != nil {
            clearGhost()
            return
        }

        // Right arrow at end of line accepts ghost
        if event.keyCode == 124 /* Right Arrow */ && ghostSuggestion != nil {
            let cursorPos = selectedRange().location
            let text = string as NSString
            // Only accept if cursor is at the end of the current word
            if cursorPos >= text.length || text.character(at: cursorPos) == 0x0A {
                acceptGhost()
                return
            }
        }

        super.keyDown(with: event)
    }

    // MARK: - Disable Native Completions

    override func completions(forPartialWordRange charRange: NSRange, indexOfSelectedItem index: UnsafeMutablePointer<Int>) -> [String]? {
        // Disable native popup completions — we use ghost text instead
        return nil
    }

    // MARK: - Line Metrics

    /// First visual fragment of each logical (`\n`) line. ResultView indexes
    /// these 1:1 with `evaluateDocument` results.
    func lineMetrics() -> [(y: CGFloat, height: CGFloat)] {
        guard let layoutManager = layoutManager,
              let textContainer = textContainer else { return [] }
        layoutManager.ensureLayout(for: textContainer)

        let text = string as NSString
        var metrics: [(y: CGFloat, height: CGFloat)] = []
        var charIndex = 0
        let totalLength = text.length
        let fallbackHeight = Theme.monoFont.ascender - Theme.monoFont.descender + Theme.monoFont.leading

        while charIndex <= totalLength {
            if charIndex == totalLength {
                if totalLength > 0 && text.character(at: totalLength - 1) == 0x0A {
                    let last = metrics.last
                    metrics.append((
                        y: (last?.y ?? 0) + (last?.height ?? 0),
                        height: fallbackHeight
                    ))
                }
                break
            }

            let glyphIndex = layoutManager.glyphIndexForCharacter(at: charIndex)
            var effectiveRange = NSRange()
            let lineRect = layoutManager.lineFragmentRect(
                forGlyphAt: glyphIndex,
                effectiveRange: &effectiveRange
            )

            let isLogicalStart = charIndex == 0
                || text.character(at: charIndex - 1) == 0x0A
            if isLogicalStart {
                metrics.append((
                    y: lineRect.origin.y,
                    height: lineRect.height > 0 ? lineRect.height : fallbackHeight
                ))
            }

            let charRange = layoutManager.characterRange(
                forGlyphRange: effectiveRange,
                actualGlyphRange: nil
            )
            let nextCharIndex = NSMaxRange(charRange)
            charIndex = nextCharIndex <= charIndex ? charIndex + 1 : nextCharIndex
        }

        return metrics
    }

    // MARK: - Keyboard Shortcut Forwarding

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let wc = window?.windowController as? CalculatorWindowController

        // Shift+Cmd+C: copy current result
        if event.modifierFlags.contains([.shift, .command]),
           event.charactersIgnoringModifiers?.lowercased() == "c" {
            wc?.copyCurrentResult()
            return true
        }

        // Cmd+C / X / V / Z: no Edit menu in this LSUIElement app
        if event.modifierFlags.contains(.command),
           !event.modifierFlags.contains(.shift),
           let key = event.charactersIgnoringModifiers?.lowercased() {
            switch key {
            case "c":
                copy(nil)
                return true
            case "x":
                cut(nil)
                return true
            case "v":
                paste(nil)
                return true
            case "z":
                undoManager?.undo()
                return true
            default:
                break
            }
        }

        if event.modifierFlags.contains([.shift, .command]),
           event.charactersIgnoringModifiers?.lowercased() == "z" {
            undoManager?.redo()
            return true
        }

        // Cmd+= or Cmd++: increase font size
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers == "=" || event.charactersIgnoringModifiers == "+" {
            wc?.increaseFontSize()
            return true
        }

        // Cmd+-: decrease font size
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers == "-" {
            wc?.decreaseFontSize()
            return true
        }

        // Cmd+0: reset font size to default (13)
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers == "0" {
            Settings.shared.fontSize = 13
            return true
        }

        // Cmd+A: select all (let NSTextView handle it natively)
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers == "a" {
            selectAll(nil)
            return true
        }

        // Cmd+Q: quit app
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers == "q" {
            NSApp.terminate(nil)
            return true
        }

        // Cmd+L: toggle notes search popover
        if event.modifierFlags.contains(.command),
           !event.modifierFlags.contains(.shift),
           event.charactersIgnoringModifiers?.lowercased() == "l" {
            wc?.toggleNotesPopover()
            return true
        }

        // Cmd+N: create and switch to a new note
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "n" {
            wc?.createNewNote()
            return true
        }

        // Cmd+,: preferences
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers == "," {
            (NSApp.delegate as? AppDelegate)?.showPreferences()
            return true
        }

        return super.performKeyEquivalent(with: event)
    }
}
