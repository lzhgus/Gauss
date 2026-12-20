import Cocoa

/// Bottom bar showing the running total of all calculated results.
/// Click to copy the current total to the clipboard.
final class TotalBar: NSView {

    /// Called when the total is copied (provides the raw formatted total string).
    var onTotalCopied: ((String) -> Void)?

    /// The current formatted total string (empty when there is no total to copy).
    private(set) var currentTotalText: String = ""

    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        wantsLayer = true

        label.font = Theme.totalBarFont
        label.textColor = Theme.totalBarText
        label.backgroundColor = .clear
        label.isBezeled = false
        label.isEditable = false
        label.isSelectable = false
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        // Accessibility
        setAccessibilityIdentifier("totalBar")
        setAccessibilityLabel("Total")
        setAccessibilityRole(.staticText)
    }

    override func updateLayer() {
        layer?.backgroundColor = Theme.totalBarBackground.cgColor
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if !currentTotalText.isEmpty {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func mouseDown(with event: NSEvent) {
        copyTotalToPasteboard()
    }

    /// Copies the current total to the general pasteboard and notifies `onTotalCopied`.
    @discardableResult
    func copyTotalToPasteboard() -> Bool {
        guard !currentTotalText.isEmpty else { return false }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(currentTotalText, forType: .string)
        onTotalCopied?(currentTotalText)
        return true
    }

    func update(totalText: String) {
        if totalText.isEmpty || totalText == "0" {
            currentTotalText = ""
            label.stringValue = ""
            setAccessibilityValue("")
            toolTip = nil
        } else {
            currentTotalText = totalText
            label.stringValue = "Total: \(totalText)"
            setAccessibilityValue("Total: \(totalText)")
            toolTip = "Click to copy total"
        }
        label.textColor = Theme.totalBarText
        window?.invalidateCursorRects(for: self)
    }
}
