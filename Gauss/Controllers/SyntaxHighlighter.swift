import Cocoa
import GaussEngine

/// Applies syntax highlighting colors to the CalcTextView's text storage
/// directly from the engine's exact UTF-16 `SpannedToken` ranges.
final class SyntaxHighlighter {

    /// Apply syntax highlighting to the text storage using the given line results.
    func apply(to textStorage: NSTextStorage, results: [GaussEngine.LineResult]) {
        let fullText = textStorage.string as NSString
        let totalLength = fullText.length
        guard totalLength > 0 else { return }

        textStorage.beginEditing()

        // Reset to default text color and font
        let defaultAttrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: Theme.textPrimary,
            .font: Theme.monoFont,
        ]
        textStorage.setAttributes(defaultAttrs, range: NSRange(location: 0, length: totalLength))

        // Process each line using exact UTF-16 ranges from result.spannedTokens
        var lineStart = 0
        for result in results {
            if lineStart >= totalLength {
                break
            }
            let lineRange = fullText.lineRange(for: NSRange(location: lineStart, length: 0))
            let lineEnd = min(NSMaxRange(lineRange), totalLength)

            switch result.lineType {
            case .header:
                textStorage.addAttribute(.foregroundColor, value: Theme.headerColor, range: lineRange)

            case .comment:
                textStorage.addAttribute(.foregroundColor, value: Theme.commentColor, range: lineRange)

            case .expression, .label, .empty:
                for spanned in result.spannedTokens {
                    guard spanned.range.location != NSNotFound, spanned.range.length > 0 else { continue }
                    let rawStart = lineRange.location + spanned.range.location
                    let clampedStart = max(lineRange.location, min(rawStart, lineEnd))
                    let rawEnd = rawStart + spanned.range.length
                    let clampedEnd = max(clampedStart, min(rawEnd, lineEnd))
                    let length = clampedEnd - clampedStart
                    guard length > 0 else { continue }

                    let color = Self.color(for: spanned.kind)
                    textStorage.addAttribute(
                        .foregroundColor,
                        value: color,
                        range: NSRange(location: clampedStart, length: length)
                    )
                }
            }

            lineStart = NSMaxRange(lineRange)
        }

        textStorage.endEditing()
    }

    /// Maps a ``TokenSemanticKind`` to its adaptive theme color.
    static func color(for kind: TokenSemanticKind) -> NSColor {
        switch kind {
        case .header:      return Theme.headerColor
        case .comment:     return Theme.commentColor
        case .label:       return Theme.textSecondary
        case .number:      return Theme.numberColor
        case .unit:        return Theme.unitColor
        case .currency:    return Theme.currencyColor
        case .function:    return Theme.functionColor
        case .operator:    return Theme.operatorColor
        case .parenthesis: return Theme.parenthesisColor
        case .keyword:     return Theme.keywordColor
        case .variable:    return Theme.variableColor
        case .assignment:  return Theme.assignmentColor
        case .string:      return Theme.stringColor
        case .color:       return Theme.resultDev
        }
    }
}
