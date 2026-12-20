import Foundation

/// Stores variables, line results, and provides aggregate values (prev, sum, avg)
/// for the evaluator to reference during expression evaluation.
public final class Context {
    /// User-defined variables (case-insensitive keys).
    private var variableStore: [String: Value] = [:]
    /// Preserves the most recent display casing of each defined variable name.
    private var variableNames: [String: String] = [:]

    /// Set a variable (case-insensitive).
    public func setVariable(_ name: String, _ value: Value) {
        let key = name.lowercased()
        variableStore[key] = value
        variableNames[key] = name
    }

    /// Get a variable (case-insensitive).
    public func getVariable(_ name: String) -> Value? {
        variableStore[name.lowercased()]
    }

    /// Names of all variables currently defined in this context (sorted case-insensitively).
    public var definedVariableNames: [String] {
        variableNames.values.sorted { $0.lowercased() < $1.lowercased() }
    }

    /// Results for each line index.
    public var lineResults: [Int: Value] = [:]

    /// The index of the line currently being evaluated.
    public var currentLineIndex: Int = 0

    public init() {}

    /// The result of the previous line (currentLineIndex - 1), or nil if none.
    public var prev: Value? {
        lineResults[currentLineIndex - 1]
    }

    /// Sum all numbers, currencies and units in lineResults for indices 0..<currentLineIndex.
    /// When every value is a currency, the sum is in the currency of the first one; when every
    /// value is a unit of one category, it is in the unit of the first one. Any other mix is
    /// summed numerically. Percentages are not summable amounts and are skipped.
    /// - Parameter convert: Returns the amount of a value in the currency or unit of another
    ///   value, or nil when it cannot be converted (the sum is then undefined).
    public func sum(convert: (Value, Value) -> Double?) -> Value {
        let values = (0..<currentLineIndex).compactMap { lineResults[$0] }.filter {
            switch $0 {
            case .number, .currency, .unit: return true
            default: return false
            }
        }
        guard !values.isEmpty else { return .number(0) }

        if let total = convertedTotal(values, convert: convert) {
            return total
        }
        return .number(values.compactMap(\.numericValue).reduce(0, +))
    }

    /// Average of all numbers, currencies, units and percentages for indices 0..<currentLineIndex.
    /// Currencies and units are converted the same way as in ``sum(convert:)``.
    public func avg(convert: (Value, Value) -> Double?) -> Value {
        let values = (0..<currentLineIndex).compactMap { lineResults[$0] }.filter {
            switch $0 {
            case .number, .currency, .unit, .percentage: return true
            default: return false
            }
        }
        guard !values.isEmpty else { return .number(0) }
        let count = Double(values.count)

        switch convertedTotal(values, convert: convert) {
        case .currency(let total, let code)?:
            return .currency(total / count, code)
        case .unit(let total, let id, let category)?:
            return .unit(total / count, id, category)
        case let failed?:
            return failed
        case nil:
            return .number(values.compactMap(\.numericValue).reduce(0, +) / count)
        }
    }

    /// Total of `values` in the currency or unit of the first value, when all values are
    /// currencies or all are units of the first value's category; `.undefined` when one of
    /// them cannot be converted. Returns nil for any other mix.
    private func convertedTotal(_ values: [Value], convert: (Value, Value) -> Double?) -> Value? {
        guard let first = values.first else { return nil }
        let sameKind = values.allSatisfy { value in
            switch (value, first) {
            case (.currency, .currency):
                return true
            case (.unit(_, _, let category), .unit(_, _, let firstCategory)):
                return category == firstCategory
            default:
                return false
            }
        }
        guard sameKind else { return nil }

        var total: Double = 0
        for value in values {
            guard let amount = convert(value, first) else { return .undefined }
            total += amount
        }
        switch first {
        case .currency(_, let code):
            return .currency(total, code)
        case .unit(_, let id, let category):
            return .unit(total, id, category)
        default:
            return nil
        }
    }

    /// Sum all numbers, currencies and units across all evaluated lines in `lineResults`.
    /// Uses the same currency/unit conversion rules as ``sum(convert:)``.
    /// Returns `.undefined` when there are no summable values.
    public func total(convert: (Value, Value) -> Double?) -> Value {
        let values = lineResults.keys.sorted().compactMap { lineResults[$0] }.filter {
            switch $0 {
            case .number, .currency, .unit: return true
            default: return false
            }
        }
        guard !values.isEmpty else { return .undefined }

        if let total = convertedTotal(values, convert: convert) {
            return total
        }
        return .number(values.compactMap(\.numericValue).reduce(0, +))
    }

    /// Clears all state.
    public func reset() {
        variableStore.removeAll()
        variableNames.removeAll()
        lineResults.removeAll()
        currentLineIndex = 0
    }
}
