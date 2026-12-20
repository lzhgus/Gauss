import Foundation

/// Converts a stream of ``Token``s into an ``Expression`` AST.
///
/// This is the second stage of the GaussEngine pipeline:
///   raw string → Tokenizer → [Token] → **Matcher** → Expression? → Evaluator → Value
///
/// The matcher uses precedence climbing for arithmetic and handles special
/// patterns (assignment, percentage, conversion) before falling through to
/// general expression parsing.
public struct Matcher {
    private let definitions: DefinitionLoader

    public init(definitions: DefinitionLoader) {
        self.definitions = definitions
    }

    // MARK: - Public API

    /// Parse a token array into an expression AST, or nil for empty / structural lines.
    public func match(_ tokens: [Token]) -> Expression? {
        match(tokens, definedVariables: [], definedFunctions: [])
    }

    /// Parse a token array into an expression AST, taking currently defined variable keys
    /// and inline user-defined function keys (lowercased) into account.
    public func match(
        _ tokens: [Token],
        definedVariables: Set<String>,
        definedFunctions: Set<String> = []
    ) -> Expression? {
        matchInternal(
            tokens,
            definedVariables: definedVariables,
            definedFunctions: definedFunctions,
            allowUnresolvedFunctionCalls: false
        )
    }

    private func matchInternal(
        _ tokens: [Token],
        definedVariables: Set<String>,
        definedFunctions: Set<String>,
        allowUnresolvedFunctionCalls: Bool
    ) -> Expression? {
        guard !tokens.isEmpty else { return nil }

        // Strip leading label token if present
        var working = tokens
        if case .label = working[0] {
            working = Array(working.dropFirst())
            guard !working.isEmpty else { return nil }
        }

        // 1. Structure tokens — headers and comments produce no expression.
        if case .header = working[0] { return nil }
        if case .comment = working[0] { return nil }

        // 1.5. Inline user-defined function: `name(p1, p2) = expr`
        if let fnDef = tryFunctionDefinition(
            working,
            definedVariables: definedVariables,
            definedFunctions: definedFunctions
        ) {
            return fnDef
        }

        // 2. Assignment: identifier = expr
        // The right-hand side is matched like a whole line, so conversions and
        // percentage patterns work after "=" too.
        if working.count >= 3,
           case .identifier(let name) = working[0],
           case .assignment = working[1] {
            let rhsTokens = Array(working.dropFirst(2))
            guard let rhs = matchInternal(
                rhsTokens,
                definedVariables: definedVariables,
                definedFunctions: definedFunctions,
                allowUnresolvedFunctionCalls: allowUnresolvedFunctionCalls
            ) else { return nil }
            return .assignment(name, rhs)
        }

        // 3. Compound assignment: identifier += expr (right-hand side matched like a whole line)
        if working.count >= 3,
           case .identifier(let name) = working[0],
           case .compoundAssignment(let op) = working[1] {
            let rhsTokens = Array(working.dropFirst(2))
            guard let rhs = matchInternal(
                rhsTokens,
                definedVariables: definedVariables,
                definedFunctions: definedFunctions,
                allowUnresolvedFunctionCalls: allowUnresolvedFunctionCalls
            ) else { return nil }
            return .compoundAssignment(name, op, rhs)
        }

        // 3.5. Strip inline "quoted" comments and harmless natural-language label words
        working = stripInlineQuotedComments(working)
        guard !working.isEmpty else { return nil }
        working = stripHarmlessNaturalLanguageLabels(
            working,
            definedVariables: definedVariables,
            definedFunctions: definedFunctions
        )
        guard !working.isEmpty else { return nil }

        // 3.75. Time in timezone: "time in London" / "time to Tokyo"
        if working.count == 3,
           case .identifier(let head) = working[0], head.lowercased() == "time",
           case .identifier(let targetZone) = working[2] {
            switch working[1] {
            case .keyword(.in), .keyword(.to), .keyword(.as):
                if TimeZoneConverter.resolve(targetZone) != nil {
                    return .timeInZone(targetZone)
                }
            default:
                break
            }
        }

        // 4. Reverse percentage patterns (before conversion/percentage to avoid conflicts)
        if let revPctExpr = tryReversePercentage(
            working,
            definedVariables: definedVariables,
            definedFunctions: definedFunctions,
            allowUnresolvedFunctionCalls: allowUnresolvedFunctionCalls
        ) {
            return revPctExpr
        }

        // 5. "between...and" patterns: random, midpoint, unit between dates
        if let betweenExpr = tryBetweenPattern(
            working,
            definedVariables: definedVariables,
            definedFunctions: definedFunctions,
            allowUnresolvedFunctionCalls: allowUnresolvedFunctionCalls
        ) {
            return betweenExpr
        }

        // 6. Date range: date TO date (before conversion to avoid "today to tomorrow" being a conversion)
        if let dateRangeExpr = tryDateRange(
            working,
            definedVariables: definedVariables,
            definedFunctions: definedFunctions,
            allowUnresolvedFunctionCalls: allowUnresolvedFunctionCalls
        ) {
            return dateRangeExpr
        }

        // 7. Conversion suffix: ... in/to/as identifier (at the end)
        if let convExpr = tryConversion(
            working,
            definedVariables: definedVariables,
            definedFunctions: definedFunctions,
            allowUnresolvedFunctionCalls: allowUnresolvedFunctionCalls
        ) {
            return convExpr
        }

        // 8. Percentage patterns: percentage of/on/off expr
        if let pctExpr = tryPercentagePattern(
            working,
            definedVariables: definedVariables,
            definedFunctions: definedFunctions,
            allowUnresolvedFunctionCalls: allowUnresolvedFunctionCalls
        ) {
            return pctExpr
        }

        // 9. General expression (arithmetic, literals, functions, etc.)
        var parser = ExpressionParser(
            tokens: working,
            definitions: definitions,
            definedVariables: definedVariables,
            definedFunctions: definedFunctions,
            allowUnresolvedFunctionCalls: allowUnresolvedFunctionCalls
        )
        let expr = parser.parseExpression(minPrecedence: 0)
        return expr
    }

    // MARK: - Inline Function Definitions

    /// Matches `fnName(param1, param2, ...) = bodyExpr`.
    private func tryFunctionDefinition(
        _ tokens: [Token],
        definedVariables: Set<String>,
        definedFunctions: Set<String>
    ) -> Expression? {
        guard tokens.count >= 5,
              case .identifier(let fnName) = tokens[0],
              case .leftParen = tokens[1] else {
            return nil
        }

        var params: [String] = []
        var closeIdx: Int? = nil
        var i = 2
        var expectParam = true
        while i < tokens.count {
            switch tokens[i] {
            case .identifier(let paramName) where expectParam:
                params.append(paramName)
                expectParam = false
                i += 1
            case .comma where !expectParam:
                expectParam = true
                i += 1
            case .rightParen where !expectParam:
                closeIdx = i
                i = tokens.count
            default:
                return nil
            }
        }

        guard let rParenIdx = closeIdx,
              !params.isEmpty,
              rParenIdx + 2 < tokens.count,
              case .assignment = tokens[rParenIdx + 1] else {
            return nil
        }

        let rhsTokens = Array(tokens[(rParenIdx + 2)...])
        let bodyVars = definedVariables.union(params.map { $0.lowercased() })
        let bodyFns = definedFunctions.union([fnName.lowercased()])
        guard let body = matchInternal(
            rhsTokens,
            definedVariables: bodyVars,
            definedFunctions: bodyFns,
            allowUnresolvedFunctionCalls: true
        ) else {
            return nil
        }
        return .functionDefinition(fnName, params, body)
    }

    // MARK: - Natural Language Tolerance

    /// Strips inline `"quoted"` comment tokens when they appear inside a numeric/arithmetic
    /// expression (e.g. `100 "rent" + 50 "wifi"`), while preserving standalone strings and
    /// string conversions (`"hello" in base64`, `"aGVsbG8=" in decoded`).
    private func stripInlineQuotedComments(_ tokens: [Token]) -> [Token] {
        let hasString = tokens.contains {
            if case .string = $0 { return true }
            return false
        }
        guard hasString else { return tokens }

        // Preserve standalone string literal
        if tokens.count == 1 { return tokens }

        // Preserve string conversions: `"..." in/to/as <target>`
        if tokens.count == 3, case .string = tokens[0], case .identifier = tokens[2] {
            switch tokens[1] {
            case .keyword(.in), .keyword(.to), .keyword(.as):
                return tokens
            default:
                break
            }
        }

        // Only treat `.string` tokens as inline comments when mixed with numeric/currency/operator tokens
        let hasNumericOrOp = tokens.contains { tok in
            switch tok {
            case .number, .hexNumber, .binaryNumber, .octalNumber, .percentage, .currency, .op:
                return true
            case .keyword(.plus), .keyword(.minus), .keyword(.times), .keyword(.divide):
                return true
            default:
                return false
            }
        }
        guard hasNumericOrOp else { return tokens }

        return tokens.filter {
            if case .string = $0 { return false }
            return true
        }
    }

    /// Strips unknown label words placed directly before a currency/number inside an expression
    /// that contains an arithmetic operator (e.g. `coffee $5 + cake $4` → `$5 + $4`), while
    /// keeping standalone unknown variables (`foo`, `foo + 5`) untouched so they stay `.undefined`.
    private func stripHarmlessNaturalLanguageLabels(
        _ tokens: [Token],
        definedVariables: Set<String>,
        definedFunctions: Set<String>
    ) -> [Token] {
        let hasArithmeticOp = tokens.contains { tok in
            switch tok {
            case .op:
                return true
            case .keyword(.plus), .keyword(.minus), .keyword(.times), .keyword(.divide):
                return true
            default:
                return false
            }
        }
        guard hasArithmeticOp else { return tokens }

        var result: [Token] = []
        result.reserveCapacity(tokens.count)

        for i in 0..<tokens.count {
            if case .identifier(let name) = tokens[i],
               i + 1 < tokens.count,
               isImmediateValueToken(tokens[i + 1]),
               isOperandStartPosition(tokens: tokens, index: i),
               isHarmlessLabelIdentifier(name, definedVariables: definedVariables, definedFunctions: definedFunctions) {
                continue
            }
            result.append(tokens[i])
        }
        return result
    }

    private func isImmediateValueToken(_ token: Token) -> Bool {
        switch token {
        case .currency, .number, .percentage:
            return true
        default:
            return false
        }
    }

    private func isOperandStartPosition(tokens: [Token], index i: Int) -> Bool {
        if i == 0 { return true }
        switch tokens[i - 1] {
        case .op, .leftParen, .assignment, .compoundAssignment,
             .keyword(.plus), .keyword(.minus), .keyword(.times), .keyword(.divide):
            return true
        default:
            return false
        }
    }

    private func isHarmlessLabelIdentifier(
        _ name: String,
        definedVariables: Set<String>,
        definedFunctions: Set<String>
    ) -> Bool {
        let lower = name.lowercased()
        if definedVariables.contains(lower) { return false }
        if definedFunctions.contains(lower) { return false }
        if definitions.functions.contains(lower) || definitions.functions.contains(name) { return false }
        if definitions.lookupUnit(variant: name) != nil { return false }
        if definitions.currencyByVariant[lower] != nil || definitions.currencyByCode[name.uppercased()] != nil { return false }
        if SpecialToken.from(identifier: name) != nil { return false }
        if lower == "pi" || lower == "e" { return false }
        if monthNumber(for: lower) != nil { return false }
        let reservedWords: Set<String> = ["between", "and", "what", "is", "random", "midpoint", "time"]
        if reservedWords.contains(lower) { return false }
        return true
    }

    // MARK: - Conversion Suffix

    /// Checks if the token list ends with `keyword(in/to/as) identifier` and peels
    /// off the suffix, parsing the prefix as the source expression.
    private func tryConversion(
        _ tokens: [Token],
        definedVariables: Set<String>,
        definedFunctions: Set<String>,
        allowUnresolvedFunctionCalls: Bool
    ) -> Expression? {
        guard tokens.count >= 3 else { return nil }
        let last = tokens[tokens.count - 1]
        let secondLast = tokens[tokens.count - 2]

        guard case .identifier(let target) = last else { return nil }

        let isConversionKeyword: Bool
        switch secondLast {
        case .keyword(.in), .keyword(.to), .keyword(.as):
            isConversionKeyword = true
        default:
            isConversionKeyword = false
        }

        guard isConversionKeyword else { return nil }

        let prefixTokens = Array(tokens.dropLast(2))
        guard !prefixTokens.isEmpty else { return nil }

        var parser = ExpressionParser(
            tokens: prefixTokens,
            definitions: definitions,
            definedVariables: definedVariables,
            definedFunctions: definedFunctions,
            allowUnresolvedFunctionCalls: allowUnresolvedFunctionCalls
        )
        guard let source = parser.parseExpression(minPrecedence: 0) else { return nil }
        return .conversion(source, target)
    }

    // MARK: - Reverse Percentage Patterns

    /// Matches reverse percentage and percentage-comparison patterns:
    ///  - `X% of what is Y` → percentOfWhatIs
    ///  - `X% on what is Y` → percentOnWhatIs
    ///  - `X% off what is Y` → percentOffWhatIs
    ///  - `A as [a] % of B` → whatPercentOf
    ///  - `A as [a] % on B` → asPercentOn
    ///  - `A as [a] % off B` → asPercentOff
    ///  - `X is what % of Y` → whatPercentOf
    ///  - `X is Y% off what` → isPercentOffWhat
    private func tryReversePercentage(
        _ tokens: [Token],
        definedVariables: Set<String>,
        definedFunctions: Set<String>,
        allowUnresolvedFunctionCalls: Bool
    ) -> Expression? {
        // Pattern 1: "X% of/on/off what is Y"
        // Tokens: percentage(X), keyword(.of/.on/.off), identifier("what"), identifier("is"), ...expr...
        if tokens.count >= 5,
           case .percentage(let pct) = tokens[0],
           case .identifier(let w2) = tokens[2], w2.lowercased() == "what",
           case .identifier(let w3) = tokens[3], w3.lowercased() == "is" {
            let restTokens = Array(tokens.dropFirst(4))
            var parser = ExpressionParser(
                tokens: restTokens,
                definitions: definitions,
                definedVariables: definedVariables,
                definedFunctions: definedFunctions,
                allowUnresolvedFunctionCalls: allowUnresolvedFunctionCalls
            )
            switch tokens[1] {
            case .keyword(.of):
                guard let expr = parser.parseExpression(minPrecedence: 0) else { return nil }
                return .percentOfWhatIs(pct, expr)
            case .keyword(.on):
                guard let expr = parser.parseExpression(minPrecedence: 0) else { return nil }
                return .percentOnWhatIs(pct, expr)
            case .keyword(.off):
                guard let expr = parser.parseExpression(minPrecedence: 0) else { return nil }
                return .percentOffWhatIs(pct, expr)
            default:
                break
            }
        }

        // Pattern 2: "A as [a] % of/on/off B"
        for i in 0..<tokens.count {
            if case .keyword(.as) = tokens[i], i > 0 {
                var cursor = i + 1
                if cursor < tokens.count,
                   case .identifier(let article) = tokens[cursor],
                   article.lowercased() == "a" {
                    cursor += 1
                }
                if cursor + 2 < tokens.count,
                   case .op(.mod) = tokens[cursor] {
                    let modeToken = tokens[cursor + 1]
                    let lhsTokens = Array(tokens[0..<i])
                    let rhsTokens = Array(tokens[(cursor + 2)...])
                    guard !lhsTokens.isEmpty, !rhsTokens.isEmpty else { continue }
                    var lhsParser = ExpressionParser(
                        tokens: lhsTokens,
                        definitions: definitions,
                        definedVariables: definedVariables,
                        definedFunctions: definedFunctions,
                        allowUnresolvedFunctionCalls: allowUnresolvedFunctionCalls
                    )
                    var rhsParser = ExpressionParser(
                        tokens: rhsTokens,
                        definitions: definitions,
                        definedVariables: definedVariables,
                        definedFunctions: definedFunctions,
                        allowUnresolvedFunctionCalls: allowUnresolvedFunctionCalls
                    )
                    guard let lhs = lhsParser.parseExpression(minPrecedence: 0),
                          let rhs = rhsParser.parseExpression(minPrecedence: 0) else { continue }
                    switch modeToken {
                    case .keyword(.of):
                        return .whatPercentOf(lhs, rhs)
                    case .keyword(.on):
                        return .asPercentOn(lhs, rhs)
                    case .keyword(.off):
                        return .asPercentOff(lhs, rhs)
                    default:
                        break
                    }
                }
            }
        }

        // Find "is" token position for the next two patterns
        var isIndex: Int? = nil
        for i in 0..<tokens.count {
            if case .identifier(let w) = tokens[i], w.lowercased() == "is" {
                isIndex = i
                break
            }
        }
        guard let isIdx = isIndex, isIdx > 0 else { return nil }

        // Pattern 3: "X is what % of Y"
        // Tokens: ...expr..., identifier("is"), identifier("what"), op(.mod), keyword(.of), ...expr...
        if isIdx + 4 <= tokens.count,
           case .identifier(let w1) = tokens[isIdx + 1], w1.lowercased() == "what",
           case .op(.mod) = tokens[isIdx + 2],
           case .keyword(.of) = tokens[isIdx + 3] {
            let lhsTokens = Array(tokens[0..<isIdx])
            let rhsTokens = Array(tokens[(isIdx + 4)...])
            guard !lhsTokens.isEmpty, !rhsTokens.isEmpty else { return nil }
            var lhsParser = ExpressionParser(
                tokens: lhsTokens,
                definitions: definitions,
                definedVariables: definedVariables,
                definedFunctions: definedFunctions,
                allowUnresolvedFunctionCalls: allowUnresolvedFunctionCalls
            )
            var rhsParser = ExpressionParser(
                tokens: rhsTokens,
                definitions: definitions,
                definedVariables: definedVariables,
                definedFunctions: definedFunctions,
                allowUnresolvedFunctionCalls: allowUnresolvedFunctionCalls
            )
            guard let lhs = lhsParser.parseExpression(minPrecedence: 0),
                  let rhs = rhsParser.parseExpression(minPrecedence: 0) else { return nil }
            return .whatPercentOf(lhs, rhs)
        }

        // Pattern 4: "X is Y% off what"
        // Tokens: ...expr..., identifier("is"), percentage(Y), keyword(.off), identifier("what")
        if isIdx + 3 < tokens.count,
           case .percentage(let pct) = tokens[isIdx + 1],
           case .keyword(.off) = tokens[isIdx + 2],
           case .identifier(let w1) = tokens[isIdx + 3], w1.lowercased() == "what" {
            let lhsTokens = Array(tokens[0..<isIdx])
            guard !lhsTokens.isEmpty else { return nil }
            var lhsParser = ExpressionParser(
                tokens: lhsTokens,
                definitions: definitions,
                definedVariables: definedVariables,
                definedFunctions: definedFunctions,
                allowUnresolvedFunctionCalls: allowUnresolvedFunctionCalls
            )
            guard let lhs = lhsParser.parseExpression(minPrecedence: 0) else { return nil }
            return .isPercentOffWhat(lhs, pct)
        }

        return nil
    }

    // MARK: - Between Patterns

    /// Matches "random [number] between X and Y", "midpoint between X and Y",
    /// and "UNIT between DATE and DATE" (e.g. "weeks between October 21 and December 2").
    private func tryBetweenPattern(
        _ tokens: [Token],
        definedVariables: Set<String>,
        definedFunctions: Set<String>,
        allowUnresolvedFunctionCalls: Bool
    ) -> Expression? {
        guard tokens.count >= 4 else { return nil }
        guard case .identifier(let firstWord) = tokens[0] else { return nil }

        let lower = firstWord.lowercased()

        // Determine pattern type
        let isRandom = lower == "random"
        let isMidpoint = lower == "midpoint"
        let isTimeUnit: Bool = {
            if let (_, cat) = definitions.unitsByVariant[lower] {
                return cat.category == "time"
            }
            return false
        }()

        guard isRandom || isMidpoint || isTimeUnit else { return nil }

        // Find "between" — may be at index 1 or 2 (if "random number between")
        var betweenIdx: Int? = nil
        let searchLimit = min(3, tokens.count)
        for i in 1..<searchLimit {
            if case .identifier(let w) = tokens[i], w.lowercased() == "between" {
                betweenIdx = i
                break
            }
        }
        guard let bIdx = betweenIdx else { return nil }

        // Find "and" after "between"
        var andIdx: Int? = nil
        for i in (bIdx + 1)..<tokens.count {
            if case .identifier(let w) = tokens[i], w.lowercased() == "and" {
                andIdx = i
                break
            }
        }
        guard let aIdx = andIdx else { return nil }

        let lhsTokens = Array(tokens[(bIdx + 1)..<aIdx])
        let rhsTokens = Array(tokens[(aIdx + 1)...])
        guard !lhsTokens.isEmpty, !rhsTokens.isEmpty else { return nil }

        var lhsParser = ExpressionParser(
            tokens: lhsTokens,
            definitions: definitions,
            definedVariables: definedVariables,
            definedFunctions: definedFunctions,
            allowUnresolvedFunctionCalls: allowUnresolvedFunctionCalls
        )
        var rhsParser = ExpressionParser(
            tokens: rhsTokens,
            definitions: definitions,
            definedVariables: definedVariables,
            definedFunctions: definedFunctions,
            allowUnresolvedFunctionCalls: allowUnresolvedFunctionCalls
        )
        guard let lhs = lhsParser.parseExpression(minPrecedence: 0),
              let rhs = rhsParser.parseExpression(minPrecedence: 0) else { return nil }

        if isRandom { return .randomBetween(lhs, rhs) }
        if isMidpoint { return .midpointBetween(lhs, rhs) }
        if isTimeUnit { return .unitBetweenDates(lower, lhs, rhs) }

        return nil
    }

    // MARK: - Date Range

    /// Matches "date TO date" patterns like "March 20 to June 5" or "today to tomorrow".
    private func tryDateRange(
        _ tokens: [Token],
        definedVariables: Set<String>,
        definedFunctions: Set<String>,
        allowUnresolvedFunctionCalls: Bool
    ) -> Expression? {
        // Find keyword(.to) in the token stream
        var toIdx: Int? = nil
        for i in 0..<tokens.count {
            if case .keyword(.to) = tokens[i] {
                toIdx = i
                break
            }
        }
        guard let tIdx = toIdx, tIdx > 0, tIdx < tokens.count - 1 else { return nil }

        let lhsTokens = Array(tokens[0..<tIdx])
        let rhsTokens = Array(tokens[(tIdx + 1)...])

        // Both sides must contain date-like tokens (month names or date keywords)
        guard containsDatePattern(lhsTokens) && containsDatePattern(rhsTokens) else {
            return nil
        }

        var lhsParser = ExpressionParser(
            tokens: lhsTokens,
            definitions: definitions,
            definedVariables: definedVariables,
            definedFunctions: definedFunctions,
            allowUnresolvedFunctionCalls: allowUnresolvedFunctionCalls
        )
        var rhsParser = ExpressionParser(
            tokens: rhsTokens,
            definitions: definitions,
            definedVariables: definedVariables,
            definedFunctions: definedFunctions,
            allowUnresolvedFunctionCalls: allowUnresolvedFunctionCalls
        )
        guard let lhs = lhsParser.parseExpression(minPrecedence: 0),
              let rhs = rhsParser.parseExpression(minPrecedence: 0) else { return nil }

        return .dateRange(lhs, rhs)
    }

    /// Checks if a token sequence contains date-like elements (month names or date keywords).
    private func containsDatePattern(_ tokens: [Token]) -> Bool {
        for (i, token) in tokens.enumerated() {
            if case .identifier(let name) = token {
                let lower = name.lowercased()
                // Month name followed by a number (e.g. "March 20")
                if monthNumber(for: lower) != nil {
                    if i + 1 < tokens.count, case .number(let n) = tokens[i + 1], n >= 1, n <= 31 {
                        return true
                    }
                }
                // Special date keywords (English + Chinese)
                if let special = SpecialToken.from(identifier: name),
                   special == .today || special == .tomorrow || special == .yesterday || special == .now {
                    return true
                }
            }
            // Number followed by month name (e.g. "10 June")
            if case .number(let n) = token, n >= 1, n <= 31 {
                if i + 1 < tokens.count, case .identifier(let name) = tokens[i + 1] {
                    if monthNumber(for: name) != nil { return true }
                }
            }
        }
        return false
    }

    // MARK: - Percentage Patterns

    /// Matches `percentage of/on/off expr` or `variable of/on/off expr` at the start.
    private func tryPercentagePattern(
        _ tokens: [Token],
        definedVariables: Set<String>,
        definedFunctions: Set<String>,
        allowUnresolvedFunctionCalls: Bool
    ) -> Expression? {
        guard tokens.count >= 3 else { return nil }

        let keyword: Keyword
        switch tokens[1] {
        case .keyword(.of):  keyword = .of
        case .keyword(.on):  keyword = .on
        case .keyword(.off): keyword = .off
        default: return nil
        }

        let restTokens = Array(tokens.dropFirst(2))
        var parser = ExpressionParser(
            tokens: restTokens,
            definitions: definitions,
            definedVariables: definedVariables,
            definedFunctions: definedFunctions,
            allowUnresolvedFunctionCalls: allowUnresolvedFunctionCalls
        )
        guard let expr = parser.parseExpression(minPrecedence: 0) else { return nil }

        // Literal percentage: 20% of $150
        if case .percentage(let pct) = tokens[0] {
            switch keyword {
            case .of:  return .percentOf(pct, expr)
            case .on:  return .percentOn(pct, expr)
            case .off: return .percentOff(pct, expr)
            default:   return nil
            }
        }

        // Variable/expression-based: tax on price (where tax may be a percentage)
        if case .identifier(let name) = tokens[0] {
            // Same rule as the expression parser: `prev`, `sum`, … are special tokens, not variables.
            let leftExpr = SpecialToken.from(identifier: name).map(Expression.specialToken) ?? .variableRef(name)
            switch keyword {
            case .of:  return .dynamicPercentOf(leftExpr, expr)
            case .on:  return .dynamicPercentOn(leftExpr, expr)
            case .off: return .dynamicPercentOff(leftExpr, expr)
            default:   return nil
            }
        }

        return nil
    }
}

// MARK: - Month Name Helpers (file-private)

/// Maps month names and abbreviations to their month number (1-12).
private let _monthNumbers: [String: Int] = [
    "january": 1, "jan": 1,
    "february": 2, "feb": 2,
    "march": 3, "mar": 3,
    "april": 4, "apr": 4,
    "may": 5,
    "june": 6, "jun": 6,
    "july": 7, "jul": 7,
    "august": 8, "aug": 8,
    "september": 9, "sep": 9, "sept": 9,
    "october": 10, "oct": 10,
    "november": 11, "nov": 11,
    "december": 12, "dec": 12,
]

/// Returns the month number (1-12) for a month name, or nil.
private func monthNumber(for name: String) -> Int? {
    _monthNumbers[name.lowercased()]
}

/// Creates a Date from a month, day, and optional year (defaults to current year).
private func makeDateFromMonthDay(month: Int, day: Int, year: Int? = nil) -> Date? {
    var components = Calendar.current.dateComponents([.year], from: Date())
    if let year = year {
        components.year = year
    }
    components.month = month
    components.day = day
    components.hour = 0
    components.minute = 0
    components.second = 0
    return Calendar.current.date(from: components)
}

// MARK: - ExpressionParser (Precedence Climbing)

/// A recursive-descent parser with precedence climbing for arithmetic expressions.
private struct ExpressionParser {
    private var tokens: [Token]
    private var pos: Int
    private let definitions: DefinitionLoader
    private let definedVariables: Set<String>
    private let definedFunctions: Set<String>
    private let allowUnresolvedFunctionCalls: Bool

    init(
        tokens: [Token],
        definitions: DefinitionLoader,
        definedVariables: Set<String> = [],
        definedFunctions: Set<String> = [],
        allowUnresolvedFunctionCalls: Bool = false
    ) {
        self.tokens = tokens
        self.pos = 0
        self.definitions = definitions
        self.definedVariables = definedVariables
        self.definedFunctions = definedFunctions
        self.allowUnresolvedFunctionCalls = allowUnresolvedFunctionCalls
    }

    // MARK: - Token Access

    private var current: Token? {
        pos < tokens.count ? tokens[pos] : nil
    }

    private func peek(offset: Int = 0) -> Token? {
        let idx = pos + offset
        return idx < tokens.count ? tokens[idx] : nil
    }

    @discardableResult
    private mutating func advance() -> Token? {
        guard pos < tokens.count else { return nil }
        let tok = tokens[pos]
        pos += 1
        return tok
    }

    private var isAtEnd: Bool {
        pos >= tokens.count
    }

    // MARK: - Precedence Climbing

    /// Parse an expression with minimum precedence level.
    ///
    /// Precedence levels:
    ///  0 — additive: +, - (and keyword plus, minus)
    ///  1 — multiplicative: *, /, mod (and keyword times, divide)
    ///  2 — power: ^ (right-associative)
    ///  3 — bitwise: band, bor, bxor, lshift, rshift
    mutating func parseExpression(minPrecedence: Int) -> Expression? {
        guard var left = parseAtom() else { return nil }

        while true {
            if let (op, prec, rightAssoc) = currentBinaryOp(), prec >= minPrecedence {
                advance() // consume operator token
                let nextMin = rightAssoc ? prec : prec + 1
                guard let right = parseExpression(minPrecedence: nextMin) else { return left }
                left = .arithmetic(left, op, right)
            } else if 1 >= minPrecedence, canImplicitlyMultiply() {
                // Implicit multiplication (e.g., 2(3+4), (2)(3), (1+2)3, 2pi, 2sqrt(4))
                guard let right = parseExpression(minPrecedence: 2) else { return left }
                left = .arithmetic(left, .multiply, right)
            } else {
                break
            }
        }

        return left
    }

    /// Determines whether the current token should implicitly multiply with the previous atom.
    private func canImplicitlyMultiply() -> Bool {
        guard pos > 0, let curr = current else { return false }
        let prev = tokens[pos - 1]

        switch curr {
        case .leftParen:
            switch prev {
            case .number, .hexNumber, .binaryNumber, .octalNumber, .currency, .percentage, .rightParen, .identifier:
                return true
            default:
                return false
            }

        case .number, .hexNumber, .binaryNumber, .octalNumber, .currency, .percentage:
            if case .rightParen = prev {
                return true
            }
            return false

        case .identifier(let name):
            let validPrev: Bool
            switch prev {
            case .number, .hexNumber, .binaryNumber, .octalNumber, .currency, .rightParen:
                validPrev = true
            default:
                validPrev = false
            }
            guard validPrev else { return false }
            return isImplicitMultiplyIdentifier(name)

        default:
            return false
        }
    }

    /// Returns true for identifiers that support implicit multiplication after a number or `)`
    /// (built-in math constants and known function calls), avoiding conflicts with units/currencies.
    private func isImplicitMultiplyIdentifier(_ name: String) -> Bool {
        let lower = name.lowercased()
        if lower == "pi" || lower == "e" {
            return true
        }
        if case .leftParen = peek(offset: 1),
           definitions.functions.contains(lower)
            || definitions.functions.contains(name)
            || definedFunctions.contains(lower) {
            return true
        }
        return false
    }

    /// Returns the operator, its precedence, and whether it is right-associative,
    /// if the current token is a binary operator or keyword equivalent.
    private func currentBinaryOp() -> (Operator, Int, Bool)? {
        guard let tok = current else { return nil }
        switch tok {
        // Additive
        case .op(.add):       return (.add, 0, false)
        case .op(.subtract):  return (.subtract, 0, false)
        case .keyword(.plus): return (.add, 0, false)
        case .keyword(.minus):return (.subtract, 0, false)
        // Multiplicative
        case .op(.multiply):  return (.multiply, 1, false)
        case .op(.divide):    return (.divide, 1, false)
        case .op(.mod):       return (.mod, 1, false)
        case .keyword(.times):return (.multiply, 1, false)
        case .keyword(.divide):return (.divide, 1, false)
        // Power (right-associative)
        case .op(.power):     return (.power, 2, true)
        // Bitwise
        case .op(.band):      return (.band, 3, false)
        case .op(.bor):       return (.bor, 3, false)
        case .op(.bxor):      return (.bxor, 3, false)
        case .op(.lshift):    return (.lshift, 3, false)
        case .op(.rshift):    return (.rshift, 3, false)
        default:              return nil
        }
    }

    // MARK: - Atom Parsing

    /// Parses a single atomic expression (literal, function call, variable,
    /// parenthesized expression, unary minus, or number+unit combo).
    private mutating func parseAtom() -> Expression? {
        guard let tok = current else { return nil }

        switch tok {

        // Unary minus
        case .op(.subtract):
            advance()
            guard let operand = parseAtom() else { return nil }
            return .unaryMinus(operand)

        // Number — possibly followed by a unit, currency, or month name
        case .number(let n):
            advance()
            if let unitExpr = tryNumberUnit(n) {
                return unitExpr
            }
            if let currencyExpr = tryNumberCurrency(n) {
                return currencyExpr
            }
            // Date pattern: "10 June" (number + month name)
            if let dateExpr = tryNumberMonth(n) {
                return dateExpr
            }
            return .literal(.number(n))

        // Currency
        case .currency(let amount, let code):
            advance()
            return .literal(.currency(amount, code))

        // Percentage (standalone)
        case .percentage(let pct):
            advance()
            return .literal(.percentage(pct))

        // Hex number
        case .hexNumber(let v):
            advance()
            return .literal(.number(Double(v)))

        // Binary number
        case .binaryNumber(let v):
            advance()
            return .literal(.number(Double(v)))

        // Octal number
        case .octalNumber(let v):
            advance()
            return .literal(.number(Double(v)))

        // Hex color
        case .hexColor(let hex):
            advance()
            return .literal(.color(.hex(hex)))

        // RGB color
        case .rgbColor(let r, let g, let b):
            advance()
            return .literal(.color(.rgb(r, g, b)))

        // String
        case .string(let s):
            advance()
            return .literal(.string(s))

        // Parenthesized expression, optionally ending in a conversion: (10 eur in usd)
        case .leftParen:
            advance() // consume '('
            guard var inner = parseExpression(minPrecedence: 0) else { return nil }
            switch (current, peek(offset: 1)) {
            case (.keyword(.in), .identifier(let target)),
                 (.keyword(.to), .identifier(let target)),
                 (.keyword(.as), .identifier(let target)):
                advance() // consume conversion keyword
                advance() // consume target identifier
                inner = .conversion(inner, target)
            default:
                break
            }
            // consume ')'
            if case .rightParen = current {
                advance()
            }
            return inner

        // Identifier — could be function call, special token, month name, or variable ref
        case .identifier(let name):
            return parseIdentifier(name)

        default:
            // Skip unknown tokens
            advance()
            return nil
        }
    }

    // MARK: - Number + Unit Combo

    /// If the current token after consuming a number is a unit identifier
    /// (or the keyword `in` used as the inch unit, e.g., `1 in in px` / `5 in to cm`),
    /// combine them into a `.literal(.unit(...))`.
    private mutating func tryNumberUnit(_ value: Double) -> Expression? {
        if case .identifier(let name) = current,
           let (unitDef, category) = definitions.lookupUnit(variant: name) {
            advance() // consume the unit identifier
            return .literal(.unit(value, unitDef.id, category.category))
        }
        if case .keyword(.in) = current {
            // Only treat `in` as inch when it is not acting as the conversion keyword before a target identifier
            let nextIsTargetIdentifier: Bool
            if case .identifier = peek(offset: 1) {
                nextIsTargetIdentifier = true
            } else {
                nextIsTargetIdentifier = false
            }
            if !nextIsTargetIdentifier, let (unitDef, category) = definitions.lookupUnit(variant: "in") {
                advance()
                return .literal(.unit(value, unitDef.id, category.category))
            }
        }
        return nil
    }

    // MARK: - Number + Currency Combo

    /// If the current token after consuming a number is a currency variant name,
    /// combine them into a `.literal(.currency(...))`.
    /// Handles: `200yuan`, `200 usd`, `100 euros`
    private mutating func tryNumberCurrency(_ value: Double) -> Expression? {
        guard case .identifier(let name) = current else { return nil }
        let lower = name.lowercased()
        if let currencyDef = definitions.currencyByVariant[lower] {
            advance() // consume the currency identifier
            return .literal(.currency(value, currencyDef.code))
        }
        return nil
    }

    // MARK: - Number + Month Name (Date Literal)

    /// Matches "10 June", "10 June 2026", or "10 June, 2026" → Date literal.
    private mutating func tryNumberMonth(_ dayValue: Double) -> Expression? {
        guard dayValue >= 1, dayValue <= 31 else { return nil }
        guard case .identifier(let name) = current else { return nil }
        guard let month = monthNumber(for: name) else { return nil }
        advance() // consume month identifier
        var explicitYear: Int? = nil
        let yearOffset = (current == .comma) ? 1 : 0
        if case .number(let yr) = peek(offset: yearOffset), yr == yr.rounded(), yr >= 1900, yr <= 2100 {
            if yearOffset == 1 { advance() } // consume optional ','
            explicitYear = Int(yr)
            advance()
        }
        if let date = makeDateFromMonthDay(month: month, day: Int(dayValue), year: explicitYear) {
            return .literal(.date(date))
        }
        return nil
    }

    // MARK: - Identifier Resolution

    /// Resolves an identifier to a function call, special token, month-day date, or variable reference.
    private mutating func parseIdentifier(_ name: String) -> Expression? {
        let lower = name.lowercased()

        // Check if it's a month name followed by a day number: "March 19" or "Dec 25, 2026"
        if let month = monthNumber(for: lower) {
            if case .number(let day) = peek(offset: 1), day >= 1, day <= 31 {
                advance() // consume month identifier
                advance() // consume day number
                var explicitYear: Int? = nil
                let yearOffset = (current == .comma) ? 1 : 0
                if case .number(let yr) = peek(offset: yearOffset), yr == yr.rounded(), yr >= 1900, yr <= 2100 {
                    if yearOffset == 1 { advance() } // consume optional ','
                    explicitYear = Int(yr)
                    advance()
                }
                if let date = makeDateFromMonthDay(month: month, day: Int(day), year: explicitYear) {
                    return .literal(.date(date))
                }
            }
        }

        // Check if it's a function call: identifier followed by '('
        if case .leftParen = peek(offset: 1) {
            let isKnownFunction = definitions.functions.contains(lower)
                || definitions.functions.contains(name)
                || definedFunctions.contains(lower)
                || (allowUnresolvedFunctionCalls && !definedVariables.contains(lower) && lower != "pi" && lower != "e")
            if isKnownFunction {
                advance() // consume identifier
                advance() // consume '('
                var args: [Expression] = []
                while !isAtEnd {
                    if case .rightParen = current {
                        advance()
                        break
                    }
                    guard let arg = parseExpression(minPrecedence: 0) else {
                        break
                    }
                    args.append(arg)
                    if case .comma = current {
                        advance() // consume ',' between arguments
                        continue
                    }
                    if case .rightParen = current {
                        advance()
                        break
                    }
                    break
                }
                return .functionCall(name, args)
            }
        }

        // Check if it's a special token (standalone identifier, English or Chinese)
        if let special = SpecialToken.from(identifier: name) {
            advance()
            return .specialToken(special)
        }

        // Otherwise, it's a variable reference
        advance()
        return .variableRef(name)
    }
}
