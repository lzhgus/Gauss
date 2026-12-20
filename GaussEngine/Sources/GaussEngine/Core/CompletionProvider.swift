import Foundation

/// Provides autocomplete suggestions based on the engine's definitions.
public final class CompletionProvider {
    private let definitions: DefinitionLoader
    private var allWords: [(word: String, category: String)] = []

    public init(definitions: DefinitionLoader) {
        self.definitions = definitions
        buildWordList()
    }

    private func buildWordList() {
        // Unit variants (show the most readable variant per unit)
        for category in definitions.unitCategories {
            for unit in category.units {
                // Add the primary format name and key variants
                allWords.append((word: unit.id, category: category.category))
                for variant in unit.variants {
                    // Skip very short variants (1-2 chars) and symbols
                    if variant.count >= 3, variant.rangeOfCharacter(from: .letters) != nil {
                        allWords.append((word: variant, category: category.category))
                    }
                }
            }
        }

        // Currency names
        for currency in definitions.currencies {
            allWords.append((word: currency.code, category: "currency"))
            for variant in currency.variants {
                if variant.count >= 3, variant.rangeOfCharacter(from: .letters) != nil {
                    allWords.append((word: variant, category: "currency"))
                }
            }
        }

        // Functions
        for fn in definitions.functions {
            allWords.append((word: fn, category: "function"))
        }

        // Keywords
        let keywords = ["today", "tomorrow", "yesterday", "now", "sum", "total", "grandtotal", "average", "prev"]
        for kw in keywords {
            allWords.append((word: kw, category: "keyword"))
        }

        // Natural language operators
        let operators = ["plus", "minus", "times", "divide", "mod"]
        for op in operators {
            allWords.append((word: op, category: "operator"))
        }

        // Conversion keywords
        let conversionKeywords = ["in", "to", "as", "from", "of", "on", "off"]
        for ck in conversionKeywords {
            allWords.append((word: ck, category: "conversion"))
        }

        // Remove duplicates (keep first occurrence)
        var seen = Set<String>()
        allWords = allWords.filter { entry in
            let lower = entry.word.lowercased()
            if seen.contains(lower) { return false }
            seen.insert(lower)
            return true
        }

        // Sort alphabetically
        allWords.sort { $0.word.lowercased() < $1.word.lowercased() }
    }

    /// Returns completions for a partial word prefix.
    /// Document variables and user-defined functions matching the prefix are prioritized ahead
    /// of built-in definitions (case-insensitive, deduplicated).
    /// - Parameter prefix: The partial text to complete (case-insensitive).
    /// - Parameter variables: Variable names defined in the active document.
    /// - Parameter functions: Inline function names defined in the active document.
    /// - Parameter limit: Maximum number of suggestions.
    /// - Returns: Array of completion strings.
    public func completions(
        for prefix: String,
        variables: [String] = [],
        functions: [String] = [],
        limit: Int = 8
    ) -> [String] {
        guard prefix.count >= 2, limit > 0 else { return [] }
        let lower = prefix.lowercased()

        var results: [String] = []
        var seen = Set<String>()

        for variable in variables {
            let varLower = variable.lowercased()
            if varLower.hasPrefix(lower), varLower != lower, !seen.contains(varLower) {
                seen.insert(varLower)
                results.append(variable)
                if results.count >= limit { return results }
            }
        }

        for fn in functions {
            let fnLower = fn.lowercased()
            if fnLower.hasPrefix(lower), fnLower != lower, !seen.contains(fnLower) {
                seen.insert(fnLower)
                results.append(fn)
                if results.count >= limit { return results }
            }
        }

        for entry in allWords {
            let wordLower = entry.word.lowercased()
            if wordLower.hasPrefix(lower), wordLower != lower, !seen.contains(wordLower) {
                seen.insert(wordLower)
                results.append(entry.word)
                if results.count >= limit { break }
            }
        }
        return results
    }
}
