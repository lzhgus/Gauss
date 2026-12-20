import Foundation

/// Thread-safe wrapper around `NSDataDetector` for natural language date fallback parsing.
private final class SafeDateDetector: @unchecked Sendable {
    static let shared = SafeDateDetector()

    private let lock = NSLock()
    private let detector: NSDataDetector?
    private let isoRegex: NSRegularExpression
    private let pureNumericOrBaseRegex: NSRegularExpression
    private let weekdayNames: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"
    ]

    private init() {
        self.detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue)
        self.isoRegex = try! NSRegularExpression(pattern: #"^(\d{4})-(\d{2})-(\d{2})$"#)
        self.pureNumericOrBaseRegex = try! NSRegularExpression(
            pattern: #"^(?:0[xX][0-9a-fA-F]+|0[bB][01]+|0[oO][0-7]+|[+-]?\d+(?:[.,]\d+)?)$"#
        )
    }

    /// Parses an exact ISO-8601 calendar date (`YYYY-MM-DD`, no spaces).
    func parseISODate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let ns = trimmed as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let match = isoRegex.firstMatch(in: trimmed, options: [], range: range),
              let year = Int(ns.substring(with: match.range(at: 1))),
              let month = Int(ns.substring(with: match.range(at: 2))),
              let day = Int(ns.substring(with: match.range(at: 3))),
              year >= 1900, year <= 2100,
              month >= 1, month <= 12,
              day >= 1, day <= 31 else {
            return nil
        }

        var comps = DateComponents()
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = 0
        comps.minute = 0
        comps.second = 0
        guard let date = Calendar.current.date(from: comps) else { return nil }
        // Validate round-trip (rejects e.g. 2026-02-31)
        let verified = Calendar.current.dateComponents([.year, .month, .day], from: date)
        guard verified.year == year, verified.month == month, verified.day == day else {
            return nil
        }
        return date
    }

    /// Attempts natural-language date parsing via `NSDataDetector` with strict pre-filters
    /// so numbers, arithmetic expressions, base literals, and arbitrary variables are never hijacked.
    func detectNaturalDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 4, trimmed.count <= 64 else { return nil }

        // Reject structural / assignment / arithmetic / currency inputs
        let forbiddenChars = CharacterSet(charactersIn: "=+*^%()#$€£¥\"\\")
        if trimmed.rangeOfCharacter(from: forbiddenChars) != nil {
            return nil
        }

        let ns = trimmed as NSString
        let fullRange = NSRange(location: 0, length: ns.length)

        // Reject pure numbers and 0x/0b/0o base literals
        if pureNumericOrBaseRegex.firstMatch(in: trimmed, options: [], range: fullRange) != nil {
            return nil
        }

        // Reject single-word identifiers unless they are explicit full weekday names
        if !trimmed.contains(" ") && !trimmed.contains("/") && !trimmed.contains("-") && !trimmed.contains(",") {
            guard weekdayNames.contains(trimmed.lowercased()) else { return nil }
        }

        // Reject expressions with standalone arithmetic operators like `5 - 3` or `10 / 2`
        if trimmed.contains(" - ") || trimmed.contains(" / ") {
            return nil
        }

        lock.lock()
        defer { lock.unlock() }
        guard let detector = detector else { return nil }

        let matches = detector.matches(in: trimmed, options: [], range: fullRange)
        guard matches.count == 1,
              let match = matches.first,
              match.resultType == .date,
              match.range == fullRange,
              let date = match.date else {
            return nil
        }
        return date
    }
}

public final class GaussEngine {
    public let definitions: DefinitionLoader
    private let tokenizer: Tokenizer
    private let matcher: Matcher
    private let evaluator: Evaluator
    private let formatterLock = NSLock()
    private var _formatter: ValueFormatter
    public var formatter: ValueFormatter {
        get {
            formatterLock.lock()
            defer { formatterLock.unlock() }
            return _formatter
        }
        set {
            formatterLock.lock()
            defer { formatterLock.unlock() }
            _formatter = newValue
        }
    }
    public let context: Context
    public let currencyConverter: CurrencyConverter
    public let completionProvider: CompletionProvider

    public init() throws {
        let defs = try DefinitionLoader()
        self.definitions = defs
        self.tokenizer = Tokenizer(definitions: defs)
        self.matcher = Matcher(definitions: defs)
        let cc = CurrencyConverter()
        self.currencyConverter = cc
        self.evaluator = Evaluator(definitions: defs, currencyConverter: cc)
        self._formatter = ValueFormatter(definitions: defs)
        self.context = Context()
        self.completionProvider = CompletionProvider(definitions: defs)
    }

    /// Thread-safe, self-contained evaluation snapshot produced without mutating `self.context`.
    public struct EvaluationSnapshot: Equatable {
        public let results: [LineResult]
        public let total: Value
        public let formattedTotal: String
        public let definedVariableNames: [String]
        public let definedFunctionNames: [String]

        public init(
            results: [LineResult],
            total: Value,
            formattedTotal: String,
            definedVariableNames: [String],
            definedFunctionNames: [String]
        ) {
            self.results = results
            self.total = total
            self.formattedTotal = formattedTotal
            self.definedVariableNames = definedVariableNames
            self.definedFunctionNames = definedFunctionNames
        }
    }

    public struct LineResult: Equatable {
        public let value: Value
        public let formatted: String
        public let tokens: [Token]
        public let spannedTokens: [SpannedToken]
        public let lineType: LineType
        /// Lossless, re-parsable representation of `value` for dual-format pasteboard copy/paste.
        public let parsableString: String

        public init(
            value: Value,
            formatted: String,
            tokens: [Token],
            spannedTokens: [SpannedToken] = [],
            lineType: LineType,
            parsableString: String = ""
        ) {
            self.value = value
            self.formatted = formatted
            self.tokens = tokens
            self.spannedTokens = spannedTokens
            self.lineType = lineType
            self.parsableString = parsableString
        }
    }

    public enum LineType: Equatable {
        case expression
        case header(String)
        case comment(String)
        case label(String)   // the label text
        case empty
    }

    /// Evaluate a single line of input
    public func evaluateLine(_ input: String, lineIndex: Int = 0) -> LineResult {
        evaluateLine(input, lineIndex: lineIndex, context: context, formatter: formatter)
    }

    private func evaluateLine(
        _ input: String,
        lineIndex: Int,
        context evalContext: Context,
        formatter activeFormatter: ValueFormatter
    ) -> LineResult {
        let rawSpanned = tokenizer.tokenizeWithSpans(input)
        let tokens = rawSpanned.map(\.token)

        // Determine line type
        let trimmed = input.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            return LineResult(
                value: .undefined,
                formatted: "",
                tokens: tokens,
                spannedTokens: [],
                lineType: .empty,
                parsableString: ""
            )
        }

        if let first = tokens.first {
            switch first {
            case .header(let text):
                evalContext.markSectionBoundary(at: lineIndex)
                let spanned = classifySpannedTokens(rawSpanned, context: evalContext)
                return LineResult(
                    value: .undefined,
                    formatted: "",
                    tokens: tokens,
                    spannedTokens: spanned,
                    lineType: .header(text),
                    parsableString: ""
                )
            case .comment(let text):
                let spanned = classifySpannedTokens(rawSpanned, context: evalContext)
                return LineResult(
                    value: .undefined,
                    formatted: "",
                    tokens: tokens,
                    spannedTokens: spanned,
                    lineType: .comment(text),
                    parsableString: ""
                )
            case .label(let text):
                let exprTokens = Array(tokens.dropFirst())
                let rawExpr: String
                if let colonIdx = input.firstIndex(of: ":") {
                    rawExpr = String(input[input.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
                } else {
                    rawExpr = ""
                }
                let value = evaluateExpression(exprTokens, rawExpression: rawExpr, lineIndex: lineIndex, context: evalContext)
                let spanned = classifySpannedTokens(rawSpanned, context: evalContext)
                return LineResult(
                    value: value,
                    formatted: activeFormatter.format(value),
                    tokens: tokens,
                    spannedTokens: spanned,
                    lineType: .label(text),
                    parsableString: activeFormatter.formatParsable(value)
                )
            default:
                break
            }
        }

        // Regular expression
        let value = evaluateExpression(tokens, rawExpression: trimmed, lineIndex: lineIndex, context: evalContext)
        let spanned = classifySpannedTokens(rawSpanned, context: evalContext)
        return LineResult(
            value: value,
            formatted: activeFormatter.format(value),
            tokens: tokens,
            spannedTokens: spanned,
            lineType: .expression,
            parsableString: activeFormatter.formatParsable(value)
        )
    }

    private func evaluateExpression(
        _ exprTokens: [Token],
        rawExpression: String,
        lineIndex: Int,
        context evalContext: Context
    ) -> Value {
        evalContext.currentLineIndex = lineIndex
        evalContext.resetLineFunctionCallCount()

        // 1. Explicit clock-time timezone conversions (e.g. "8:30am EST in Beijing", "14:00 UTC to PST")
        if let tzFormatted = TimeZoneConverter.evaluateTimeConversion(rawExpression) {
            let value = Value.string(tzFormatted)
            evalContext.lineResults[lineIndex] = value
            return value
        }

        // 2. Exact ISO date literal (e.g. "2026-10-01") before arithmetic turns it into 2026 - 10 - 1
        if let isoDate = SafeDateDetector.shared.parseISODate(rawExpression) {
            let value = Value.date(isoDate)
            evalContext.lineResults[lineIndex] = value
            return value
        }

        // 3. Standard AST matching and evaluation
        if let expr = matcher.match(
            exprTokens,
            definedVariables: evalContext.definedVariableKeys,
            definedFunctions: evalContext.definedFunctionKeys
        ) {
            let value = evaluator.evaluate(expr, context: evalContext)
            if isPureAggregateExpression(expr) {
                evalContext.aggregateLines.insert(lineIndex)
            }
            if value != .undefined {
                evalContext.lineResults[lineIndex] = value
                return value
            }
            // Function definitions intentionally return .undefined and should not fall back to date detection
            if case .functionDefinition = expr {
                return .undefined
            }
        }

        // 4. Safe NSDataDetector natural date fallback (e.g. "next friday")
        if let detectedDate = SafeDateDetector.shared.detectNaturalDate(rawExpression) {
            let value = Value.date(detectedDate)
            evalContext.lineResults[lineIndex] = value
            return value
        }

        return .undefined
    }

    private func isPureAggregateExpression(_ expr: Expression) -> Bool {
        if case .specialToken(let tok) = expr {
            switch tok {
            case .sum, .total, .grandtotal, .avg, .average:
                return true
            default:
                return false
            }
        }
        return false
    }

    // MARK: - Semantic Token Classification

    private func classifySpannedTokens(
        _ raw: [(token: Token, range: NSRange)],
        context evalContext: Context
    ) -> [SpannedToken] {
        guard !raw.isEmpty else { return [] }

        let exprStartIndex: Int = {
            if case .label = raw[0].token { return 1 }
            return 0
        }()

        // Detect inline function definition header: `fnName(p1, p2) = ...`
        var fnDefParamIndices = Set<Int>()
        var fnDefNameIndex: Int? = nil
        var fnDefAssignIndex: Int? = nil
        if raw.count >= exprStartIndex + 5,
           case .identifier = raw[exprStartIndex].token,
           case .leftParen = raw[exprStartIndex + 1].token {
            var cursor = exprStartIndex + 2
            var candidateParams: [Int] = []
            var closedAt: Int? = nil
            var expectParam = true
            while cursor < raw.count {
                switch raw[cursor].token {
                case .identifier where expectParam:
                    candidateParams.append(cursor)
                    expectParam = false
                    cursor += 1
                case .comma where !expectParam:
                    expectParam = true
                    cursor += 1
                case .rightParen where !expectParam:
                    closedAt = cursor
                    cursor = raw.count
                default:
                    cursor = raw.count
                }
            }
            if let rParen = closedAt,
               !candidateParams.isEmpty,
               rParen + 1 < raw.count,
               case .assignment = raw[rParen + 1].token {
                fnDefNameIndex = exprStartIndex
                fnDefParamIndices = Set(candidateParams)
                fnDefAssignIndex = rParen + 1
            }
        }

        // Determine whether `.string` tokens on this line act as inline comments
        let exprSlice = raw[exprStartIndex...]
        let isStandaloneStringOrConversion: Bool = {
            if exprSlice.count == 1, case .string = exprSlice.first?.token {
                return true
            }
            if exprSlice.count == 3 {
                let arr = Array(exprSlice)
                if case .string = arr[0].token, case .identifier = arr[2].token {
                    switch arr[1].token {
                    case .keyword(.in), .keyword(.to), .keyword(.as):
                        return true
                    default:
                        break
                    }
                }
            }
            return false
        }()
        let hasNumericOrOp = exprSlice.contains { item in
            switch item.token {
            case .number, .hexNumber, .binaryNumber, .octalNumber, .percentage, .currency, .op:
                return true
            case .keyword(.plus), .keyword(.minus), .keyword(.times), .keyword(.divide):
                return true
            default:
                return false
            }
        }
        let stringsAreInlineComments = !isStandaloneStringOrConversion && hasNumericOrOp

        let conversionKeywords: Set<String> = [
            "hex", "hexadecimal", "bin", "binary", "oct", "octal", "dec", "decimal",
            "base64", "frombase64", "decoded", "rgb", "hsl", "unix", "timestamp",
            "date", "datetime", "sci", "scientific"
        ]
        let helperKeywords: Set<String> = [
            "pi", "e", "between", "and", "random", "midpoint", "what", "is", "time"
        ]

        var result: [SpannedToken] = []
        result.reserveCapacity(raw.count)

        for i in 0..<raw.count {
            let (token, range) = raw[i]
            let prevToken: Token? = i > exprStartIndex ? raw[i - 1].token : nil
            let nextToken: Token? = i + 1 < raw.count ? raw[i + 1].token : nil

            let kind: TokenSemanticKind
            switch token {
            case .header:
                kind = .header
            case .comment:
                kind = .comment
            case .label:
                kind = .label
            case .number, .hexNumber, .binaryNumber, .octalNumber, .percentage:
                kind = .number
            case .currency:
                kind = .currency
            case .op, .comma:
                kind = .operator
            case .assignment, .compoundAssignment:
                kind = (i == fnDefAssignIndex) ? .assignment : .operator
            case .leftParen, .rightParen:
                kind = .parenthesis
            case .keyword(let kw):
                if kw == .in, case .number = prevToken {
                    let nextIsIdentifier: Bool
                    if case .identifier = nextToken { nextIsIdentifier = true } else { nextIsIdentifier = false }
                    kind = nextIsIdentifier ? .keyword : .unit
                } else {
                    kind = .keyword
                }
            case .string:
                kind = stringsAreInlineComments ? .comment : .string
            case .hexColor, .rgbColor:
                kind = .color
            case .identifier(let name):
                if i == fnDefNameIndex {
                    kind = .function
                } else if fnDefParamIndices.contains(i) {
                    kind = .assignment
                } else {
                    kind = classifyIdentifier(
                        name,
                        isExprStart: i == exprStartIndex,
                        prevToken: prevToken,
                        nextToken: nextToken,
                        conversionKeywords: conversionKeywords,
                        helperKeywords: helperKeywords,
                        context: evalContext
                    )
                }
            }

            result.append(SpannedToken(token: token, range: range, kind: kind))
        }

        return result
    }

    private func classifyIdentifier(
        _ name: String,
        isExprStart: Bool,
        prevToken: Token?,
        nextToken: Token?,
        conversionKeywords: Set<String>,
        helperKeywords: Set<String>,
        context evalContext: Context
    ) -> TokenSemanticKind {
        let lower = name.lowercased()

        // Assignment target (e.g. `tax` in `tax = 8%` or `total` in `total += 10`)
        if isExprStart {
            if case .assignment = nextToken { return .assignment }
            if case .compoundAssignment = nextToken { return .assignment }
        }

        // Function call (built-in or user-defined, e.g. `sqrt(...)`, `tax(...)`)
        if case .leftParen = nextToken,
           definitions.functions.contains(lower)
            || definitions.functions.contains(name)
            || evalContext.getFunction(name) != nil {
            return .function
        }

        // Conversion target or immediately after a number
        let afterNumberOrConversion: Bool = {
            switch prevToken {
            case .number, .hexNumber, .binaryNumber, .octalNumber,
                 .keyword(.in), .keyword(.to), .keyword(.as):
                return true
            default:
                return false
            }
        }()

        if afterNumberOrConversion {
            if conversionKeywords.contains(lower) {
                return .keyword
            }
            if definitions.lookupUnit(variant: name) != nil {
                return .unit
            }
            if definitions.currencyByCode[name.uppercased()] != nil
                || definitions.currencyByVariant[lower] != nil {
                return .currency
            }
            if TimeZoneConverter.resolve(name) != nil {
                return .unit
            }
        }

        // Special keywords (`sum`, `total`, `grandtotal`, `avg`, `prev`, `now`, `today`, Chinese aliases...)
        if SpecialToken.from(identifier: name) != nil || helperKeywords.contains(lower) {
            if SpecialToken.from(identifier: name) != nil || evalContext.getVariable(name) == nil {
                return .keyword
            }
        }

        // Defined variable in context
        if evalContext.getVariable(name) != nil {
            return .variable
        }

        // Known currency / unit / function / timezone
        if definitions.currencyByCode[name.uppercased()] != nil
            || definitions.currencyByVariant[lower] != nil {
            return .currency
        }
        if definitions.lookupUnit(variant: name) != nil {
            return .unit
        }
        if definitions.functions.contains(lower)
            || definitions.functions.contains(name)
            || evalContext.getFunction(name) != nil {
            return .function
        }
        if TimeZoneConverter.resolve(name) != nil {
            return .unit
        }

        return .variable
    }

    /// Evaluate a multi-line document using the engine's stateful `context`.
    public func evaluateDocument(_ input: String) -> [LineResult] {
        context.reset()
        let activeFormatter = formatter
        let lines = input.components(separatedBy: "\n")
        return lines.enumerated().map { index, line in
            evaluateLine(line, lineIndex: index, context: context, formatter: activeFormatter)
        }
    }

    /// Thread-safe, isolated snapshot evaluation of a multi-line document.
    /// Uses a fresh `Context` per call while sharing read-only `definitions` and the
    /// lock-protected `currencyConverter`, safe for concurrent background execution.
    public func evaluateSnapshot(_ input: String, formatter customFormatter: ValueFormatter? = nil) -> EvaluationSnapshot {
        let localContext = Context()
        let activeFormatter = customFormatter ?? formatter
        let lines = input.components(separatedBy: "\n")
        let results = lines.enumerated().map { index, line in
            evaluateLine(line, lineIndex: index, context: localContext, formatter: activeFormatter)
        }
        let total = localContext.total { evaluator.amount(of: $0, in: $1, context: localContext) }
        return EvaluationSnapshot(
            results: results,
            total: total,
            formattedTotal: activeFormatter.format(total),
            definedVariableNames: localContext.definedVariableNames,
            definedFunctionNames: localContext.definedFunctionNames
        )
    }

    /// Re-evaluate all lines (call after variable changes)
    public func reevaluateAll(_ input: String) -> [LineResult] {
        return evaluateDocument(input) // V1: full re-eval
    }

    /// Computes the running total across all evaluated lines in the current document,
    /// using the same currency/unit conversion rules as `sum`.
    /// Returns `.undefined` when there are no summable results.
    public func documentTotal() -> Value {
        context.total { evaluator.amount(of: $0, in: $1, context: context) }
    }

    /// Names of all variables defined during the most recent document evaluation.
    public var definedVariableNames: [String] {
        context.definedVariableNames
    }

    /// Names of all inline functions defined during the most recent document evaluation.
    public var definedFunctionNames: [String] {
        context.definedFunctionNames
    }
}
