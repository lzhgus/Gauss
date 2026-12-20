import Cocoa
import GaussEngine

extension NSPasteboard.PasteboardType {
    /// Custom pasteboard type carrying a lossless, re-parsable value string for Gauss-to-Gauss paste.
    static let gaussValue = NSPasteboard.PasteboardType("com.gauss.value")
}

/// Displays calculation results aligned to the right side, matching text view line positions.
final class ResultView: NSView {

    /// Called when a result is copied (provides the formatted string).
    var onResultCopied: ((String) -> Void)?

    /// Current scroll offset from the text scroll view.
    var scrollOffset: NSPoint = .zero

    /// Custom user-dragged width (`0` means adaptive auto-sizing).
    var customWidth: CGFloat = 0

    private var lineResults: [GaussEngine.LineResult] = []
    private var lineMetrics: [(y: CGFloat, height: CGFloat)] = []
    private var textContainerInset: NSSize = NSSize(width: 8, height: 8)
    private var widthConstraint: NSLayoutConstraint?

    // Tracking area for hover & click highlight state
    private var trackingArea: NSTrackingArea?
    private(set) var hoveredLine: Int? = nil
    private(set) var clickedLine: Int? = nil
    private var clickHighlightWorkItem: DispatchWorkItem?

    override var isFlipped: Bool { true }

    // MARK: - Update

    func attachWidthConstraint() {
        let constraint = widthAnchor.constraint(equalToConstant: Self.minWidth)
        constraint.isActive = true
        widthConstraint = constraint
    }

    func update(with results: [GaussEngine.LineResult], textView: CalcTextView) {
        lineResults = results
        // Resize first and re-layout only when width actually changes, so the editor re-wraps
        // before we read its line metrics without triggering layout recursion.
        let available = superview?.bounds.width ?? 0
        let newWidth: CGFloat
        if customWidth > 0 {
            newWidth = Self.clampedCustomWidth(customWidth, available: available)
        } else {
            newWidth = Self.width(for: results, available: available)
        }
        if widthConstraint?.constant != newWidth {
            widthConstraint?.constant = newWidth
            superview?.needsLayout = true
            window?.layoutIfNeeded()
        }
        lineMetrics = textView.lineMetrics()
        textContainerInset = textView.textContainerInset
        needsDisplay = true
        updateTrackingArea()
        announceResultsIfNeeded(results)
    }

    /// Re-syncs line metrics from `textView` in response to push-based `CalculatorLayoutManager`
    /// updates (e.g. window resize or soft wrap changes) without mutating layout constraints.
    func syncLineMetrics(from textView: CalcTextView) {
        let updatedMetrics = textView.lineMetrics()
        let updatedInset = textView.textContainerInset
        let metricsChanged = updatedMetrics.count != lineMetrics.count
            || zip(updatedMetrics, lineMetrics).contains { lhs, rhs in
                abs(lhs.y - rhs.y) > 0.5 || abs(lhs.height - rhs.height) > 0.5
            }
        if metricsChanged || updatedInset != textContainerInset {
            lineMetrics = updatedMetrics
            textContainerInset = updatedInset
            needsDisplay = true
        }
    }

    static let minWidth: CGFloat = 48
    private static let maxWidth: CGFloat = 280
    private static let horizontalPadding: CGFloat = 16
    /// Results never take more than this share of the window in adaptive mode; longer values truncate with "…".
    private static let maxShareOfWindow: CGFloat = 0.45
    /// Maximum share of window width allowed when user manually drags the divider.
    static let maxCustomShareOfWindow: CGFloat = 0.60

    static func clampedCustomWidth(_ desired: CGFloat, available: CGFloat) -> CGFloat {
        let upper = available > 0 ? max(minWidth, floor(available * maxCustomShareOfWindow)) : max(minWidth, desired)
        return min(upper, max(minWidth, round(desired)))
    }

    private static func width(for results: [GaussEngine.LineResult], available: CGFloat) -> CGFloat {
        let font = Theme.monoFont
        var widest: CGFloat = 0
        for result in results where !result.formatted.isEmpty {
            let w = NSAttributedString(
                string: result.formatted,
                attributes: [.font: font]
            ).size().width
            if w > widest { widest = w }
        }
        let cap = available > 0 ? min(maxWidth, available * maxShareOfWindow) : maxWidth
        return min(cap, max(minWidth, ceil(widest) + horizontalPadding))
    }

    // MARK: - Accessibility

    private var previousResults: [GaussEngine.LineResult] = []

    private func announceResultsIfNeeded(_ results: [GaussEngine.LineResult]) {
        // Announce newly computed results to VoiceOver
        for (index, result) in results.enumerated() {
            guard !result.formatted.isEmpty else { continue }
            let prev = index < previousResults.count ? previousResults[index].formatted : ""
            if result.formatted != prev {
                NSAccessibility.post(
                    element: self,
                    notification: .valueChanged
                )
                break
            }
        }
        previousResults = results
    }

    override func isAccessibilityElement() -> Bool { true }

    override func accessibilityLabel() -> String? {
        let nonEmpty = lineResults.enumerated().compactMap { index, r -> String? in
            guard !r.formatted.isEmpty else { return nil }
            return "Line \(index + 1): \(r.formatted)"
        }
        return nonEmpty.isEmpty ? "No results" : nonEmpty.joined(separator: ", ")
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .list }

    override func setAccessibilityIdentifier(_ accessibilityIdentifier: String?) {
        super.setAccessibilityIdentifier(accessibilityIdentifier)
    }

    // Called after super.init in the view hierarchy — set identifier here via override init
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityIdentifier("resultView")
        setAccessibilityLabel("Calculation Results")
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setAccessibilityIdentifier("resultView")
        setAccessibilityLabel("Calculation Results")
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        Theme.separator.setStroke()
        let divider = NSBezierPath()
        divider.lineWidth = 1
        divider.move(to: NSPoint(x: 0.5, y: 0))
        divider.line(to: NSPoint(x: 0.5, y: bounds.height))
        divider.stroke()

        let font = Theme.monoFont
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = .right
        paragraphStyle.lineBreakMode = .byTruncatingTail

        for (index, result) in lineResults.enumerated() {
            guard !result.formatted.isEmpty,
                  index < lineMetrics.count else { continue }

            let metric = lineMetrics[index]
            let y = metric.y + textContainerInset.height - scrollOffset.y

            // Skip lines outside visible area
            guard y + metric.height > 0, y < bounds.height else { continue }

            let color = resultColor(for: result.value)
            let isClicked = clickedLine == index
            let isHovered = hoveredLine == index

            if isClicked || isHovered {
                let pillRect = NSRect(
                    x: 4,
                    y: y,
                    width: max(0, bounds.width - 4),
                    height: metric.height
                )
                let fillColor = isClicked ? Theme.resultClickBackground : Theme.resultHoverBackground
                fillColor.setFill()
                NSBezierPath(roundedRect: pillRect, xRadius: 6, yRadius: 6).fill()
            }

            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: isClicked ? color.withAlphaComponent(0.85) : color,
                .paragraphStyle: paragraphStyle,
            ]

            let drawRect = NSRect(
                x: 8,
                y: y,
                width: max(0, bounds.width - 12),
                height: metric.height
            )

            let attrStr = NSAttributedString(string: result.formatted, attributes: attrs)
            attrStr.draw(in: drawRect)
        }
    }

    // MARK: - Result Color Mapping

    private func resultColor(for value: Value) -> NSColor {
        switch value {
        case .number, .currency, .percentage:
            return Theme.resultNumber
        case .unit, .duration:
            return Theme.resultUnit
        case .date, .dateDifference:
            return Theme.resultDate
        case .color, .string:
            return Theme.resultDev
        case .undefined, .infinity, .circular:
            return Theme.textSecondary
        }
    }

    // MARK: - Click to Copy

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let lineIndex = lineAt(point: point) {
            triggerCopy(atLine: lineIndex)
        }
    }

    func triggerCopy(atLine lineIndex: Int) {
        guard lineIndex >= 0, lineIndex < lineResults.count else { return }
        let result = lineResults[lineIndex]
        guard !result.formatted.isEmpty else { return }

        clickedLine = lineIndex
        needsDisplay = true
        clickHighlightWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.clickedLine = nil
            self?.needsDisplay = true
        }
        clickHighlightWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: workItem)

        let parsable = result.parsableString.isEmpty ? result.formatted : result.parsableString
        NSPasteboard.general.clearContents()
        NSPasteboard.general.declareTypes([.string, .gaussValue], owner: nil)
        NSPasteboard.general.setString(result.formatted, forType: .string)
        NSPasteboard.general.setString(parsable, forType: .gaussValue)
        onResultCopied?(result.formatted)
    }

    // MARK: - Hover Cursor

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        updateTrackingArea()
    }

    private func updateTrackingArea() {
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        trackingArea = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeInActiveApp, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(trackingArea!)
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let newHovered = lineAt(point: point)

        // Only show pointer if the line has a result
        if let idx = newHovered, idx < lineResults.count, !lineResults[idx].formatted.isEmpty {
            NSCursor.pointingHand.set()
            if hoveredLine != idx {
                hoveredLine = idx
                needsDisplay = true
            }
        } else {
            NSCursor.arrow.set()
            if hoveredLine != nil {
                hoveredLine = nil
                needsDisplay = true
            }
        }
    }

    override func mouseExited(with event: NSEvent) {
        NSCursor.arrow.set()
        if hoveredLine != nil {
            hoveredLine = nil
            needsDisplay = true
        }
    }

    // MARK: - Hit Testing

    private func lineAt(point: NSPoint) -> Int? {
        for (index, metric) in lineMetrics.enumerated() {
            let y = metric.y + textContainerInset.height - scrollOffset.y
            if point.y >= y && point.y < y + metric.height {
                return index
            }
        }
        return nil
    }
}
