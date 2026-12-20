import Foundation

/// Thread-safe cache for reusable `NumberFormatter` and `DateFormatter` instances.
/// Both formatting lookup and `.string(from:)` execution are lock-guarded because
/// Foundation formatters are not thread-safe for concurrent use.
private final class FormatterCache: @unchecked Sendable {
    struct NumberKey: Hashable {
        let minFractionDigits: Int
        let maxFractionDigits: Int
    }

    static let shared = FormatterCache()

    private let lock = NSLock()
    private var numberFormatters: [NumberKey: NumberFormatter] = [:]
    private var dateFormatters: [String: DateFormatter] = [:]

    func formatNumber(_ value: NSNumber, minFractionDigits: Int, maxFractionDigits: Int) -> String? {
        let key = NumberKey(
            minFractionDigits: max(0, minFractionDigits),
            maxFractionDigits: max(0, maxFractionDigits)
        )
        lock.lock()
        defer { lock.unlock() }

        let formatter: NumberFormatter
        if let cached = numberFormatters[key] {
            formatter = cached
        } else {
            let created = NumberFormatter()
            created.numberStyle = .decimal
            created.minimumFractionDigits = key.minFractionDigits
            created.maximumFractionDigits = key.maxFractionDigits
            created.groupingSeparator = ","
            created.decimalSeparator = "."
            numberFormatters[key] = created
            formatter = created
        }
        return formatter.string(from: value)
    }

    func formatPlainNumber(_ value: NSNumber, maxFractionDigits: Int) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = max(0, maxFractionDigits)
        formatter.decimalSeparator = "."
        return formatter.string(from: value)
    }

    func formatDate(_ date: Date, format: String) -> String {
        lock.lock()
        defer { lock.unlock() }

        let formatter: DateFormatter
        if let cached = dateFormatters[format] {
            formatter = cached
        } else {
            let created = DateFormatter()
            created.dateFormat = format
            dateFormatters[format] = created
            formatter = created
        }
        return formatter.string(from: date)
    }
}

public struct ValueFormatter {
    private let definitions: DefinitionLoader?

    /// Maximum number of decimal places for formatted numbers (default 2).
    /// Set from the app's Settings manager.
    public var maxDecimalPlaces: Int = 2

    /// Date format string used when formatting date values (default "MMM d, yyyy").
    /// Set from the app's Settings manager.
    public var dateFormatString: String = "MMM d, yyyy"

    public init(definitions: DefinitionLoader? = nil) {
        self.definitions = definitions
    }

    public func format(_ value: Value) -> String {
        switch value {
        case .number(let n):
            return formatNumber(n)
        case .currency(let amount, let code):
            return formatCurrency(amount, code: code)
        case .unit(let amount, let unitId, _):
            // Look up the unit's format string from definitions
            let displayId = unitFormatString(unitId: unitId)
            return "\(formatNumber(amount)) \(displayId)"
        case .date(let date):
            return formatDate(date)
        case .duration(let amount, let unit):
            // Use plural/singular for common time units
            let displayUnit = formatTimeUnit(amount, unit: unit)
            return "\(formatNumber(amount)) \(displayUnit)"
        case .dateDifference(let months, let weeks, let days):
            return formatDateDifference(months: months, weeks: weeks, days: days)
        case .color(let colorValue):
            return formatColor(colorValue)
        case .string(let s):
            return s
        case .percentage(let p):
            return "\(formatNumber(p)) %"
        case .undefined:
            return ""
        case .infinity(let negative):
            return negative ? "-∞" : "∞"
        case .circular:
            return "circular"
        }
    }

    /// Returns a lossless, re-parsable string representation of `value` suitable for
    /// pasting back into Gauss (no thousands separators, full precision, unambiguous currency/unit).
    public func formatParsable(_ value: Value) -> String {
        switch value {
        case .number(let n):
            return formatLosslessNumber(n)
        case .currency(let amount, let code):
            return "\(formatLosslessNumber(amount)) \(code)"
        case .unit(let amount, let unitId, _):
            let unitToken = parsableUnitToken(unitId: unitId)
            return "\(formatLosslessNumber(amount)) \(unitToken)"
        case .percentage(let p):
            return "\(formatLosslessNumber(p))%"
        case .undefined, .circular:
            return ""
        default:
            return format(value)
        }
    }

    // MARK: - Unit Format Lookup

    /// Returns the display format string for a unit id, falling back to the id itself.
    private func unitFormatString(unitId: String) -> String {
        if let defs = definitions, let (unit, _) = defs.unitsById[unitId] {
            return unit.format
        }
        return unitId
    }

    private func parsableUnitToken(unitId: String) -> String {
        guard let defs = definitions, let (unit, _) = defs.unitsById[unitId] else {
            return unitId
        }
        if let (resolved, _) = defs.lookupUnit(variant: unit.format), resolved.id == unitId {
            return unit.format
        }
        return unitId
    }

    private func normalizeNegativeZero(_ formatted: String) -> String {
        guard formatted.hasPrefix("-") else { return formatted }
        let body = formatted.dropFirst()
        guard !body.isEmpty,
              body.contains("0"),
              body.allSatisfy({ $0 == "0" || $0 == "." || $0 == "," }) else {
            return formatted
        }
        return String(body)
    }

    private func formatLosslessNumber(_ n: Double) -> String {
        guard !n.isNaN else { return "" }
        guard n.isFinite else { return n.sign == .minus ? "-∞" : "∞" }
        let normalized = n == 0 ? 0.0 : n
        if normalized == normalized.rounded() && abs(normalized) < 1e15 {
            return String(Int64(normalized))
        }
        let raw = FormatterCache.shared.formatPlainNumber(NSNumber(value: normalized), maxFractionDigits: 12) ?? String(normalized)
        return normalizeNegativeZero(raw)
    }

    // MARK: - Number Formatting

    private func formatNumber(_ n: Double) -> String {
        guard !n.isNaN else { return "" }
        guard n.isFinite else { return n.sign == .minus ? "-∞" : "∞" }
        let normalized = n == 0 ? 0.0 : n
        if normalized == normalized.rounded() && abs(normalized) < 1e15 {
            // Integer — no decimal point
            let raw = FormatterCache.shared.formatNumber(
                NSNumber(value: normalized),
                minFractionDigits: 0,
                maxFractionDigits: 0
            ) ?? String(Int(normalized))
            return normalizeNegativeZero(raw)
        }
        // Decimal — up to maxDecimalPlaces digits, trim trailing zeros
        let raw = FormatterCache.shared.formatNumber(
            NSNumber(value: normalized),
            minFractionDigits: 0,
            maxFractionDigits: maxDecimalPlaces
        ) ?? String(normalized)
        return normalizeNegativeZero(raw)
    }

    // MARK: - Currency Formatting

    private func formatCurrency(_ amount: Double, code: String) -> String {
        guard !amount.isNaN else { return "" }
        guard amount.isFinite else { return amount.sign == .minus ? "-∞" : "∞" }
        let normalizedAmount = amount == 0 ? 0.0 : amount

        let currencyDef = definitions?.currencyByCode[code.uppercased()]
        let symbol = currencyDef?.symbol ?? currencySymbol(for: code)
        let isSuffix = currencyDef?.symbolPosition == "suffix"
        let maxDigits = max(0, maxDecimalPlaces)

        if isSuffix {
            if normalizedAmount == normalizedAmount.rounded() && abs(normalizedAmount) < 1e15 {
                return "\(formatWithCommas(Int(normalizedAmount))) \(symbol)"
            }
            let effectiveMax = (normalizedAmount != 0 && abs(normalizedAmount) < 0.01) ? max(maxDigits, 6) : maxDigits
            let raw = FormatterCache.shared.formatNumber(
                NSNumber(value: normalizedAmount),
                minFractionDigits: 0,
                maxFractionDigits: effectiveMax
            ) ?? String(normalizedAmount)
            let formatted = normalizeNegativeZero(raw)
            return "\(formatted) \(symbol)"
        }

        if normalizedAmount == normalizedAmount.rounded() && abs(normalizedAmount) < 1e15 {
            // Integer amount — no decimals (strip .00)
            return "\(symbol)\(formatWithCommas(Int(normalizedAmount)))"
        }
        // Respect maxDecimalPlaces while keeping fiat-friendly trailing zeros up to 2 digits
        // (e.g., $7.30 stays $7.30 even at precision 4, while $0.0067 keeps 4 decimal places).
        let minDigits = min(2, maxDigits)
        let raw = FormatterCache.shared.formatNumber(
            NSNumber(value: normalizedAmount),
            minFractionDigits: minDigits,
            maxFractionDigits: maxDigits
        ) ?? String(normalizedAmount)
        let formatted = normalizeNegativeZero(raw)
        let result = "\(symbol)\(formatted)"
        // Strip all-zero fractional suffix after rounding (e.g., 7.001 → $7, 7.04 at precision 1 → $7)
        if minDigits > 0 {
            let zeroSuffix = "." + String(repeating: "0", count: minDigits)
            if result.hasSuffix(zeroSuffix) {
                return String(result.dropLast(zeroSuffix.count))
            }
        }
        return result
    }

    // MARK: - Date Formatting

    private func formatDate(_ date: Date) -> String {
        FormatterCache.shared.formatDate(date, format: dateFormatString)
    }

    // MARK: - Color Formatting

    private func formatColor(_ colorValue: ColorValue) -> String {
        switch colorValue {
        case .hex(let hex):
            return "#\(hex.uppercased())"
        case .rgb(let r, let g, let b):
            return "rgb(\(r), \(g), \(b))"
        case .hsl(let h, let s, let l):
            return "hsl(\(h), \(Int(s * 100))%, \(Int(l * 100))%)"
        }
    }

    // MARK: - Date Difference Formatting

    private func formatDateDifference(months: Int, weeks: Int, days: Int) -> String {
        var parts: [String] = []
        if months > 0 {
            parts.append("\(months) \(months == 1 ? "month" : "months")")
        }
        if weeks > 0 {
            parts.append("\(weeks) \(weeks == 1 ? "week" : "weeks")")
        }
        if days > 0 {
            parts.append("\(days) \(days == 1 ? "day" : "days")")
        }
        if parts.isEmpty {
            return "0 days"
        }
        return parts.joined(separator: " ")
    }

    /// Returns a human-readable unit string with singular/plural for durations.
    private func formatTimeUnit(_ amount: Double, unit: String) -> String {
        let singular = amount == 1
        switch unit {
        case "wk":    return singular ? "week" : "weeks"
        case "day":   return singular ? "day" : "days"
        case "mo":    return singular ? "month" : "months"
        case "yr":    return singular ? "year" : "years"
        case "hr":    return singular ? "hour" : "hours"
        case "min":   return singular ? "minute" : "minutes"
        case "s":     return singular ? "second" : "seconds"
        case "workday": return singular ? "workday" : "workdays"
        default:      return unit
        }
    }

    // MARK: - Helpers

    private func currencySymbol(for code: String) -> String {
        // Look up symbol from definitions first
        if let defs = definitions,
           let currencyDef = defs.currencyByCode[code.uppercased()] {
            return currencyDef.symbol
        }
        // Fallback to common symbols
        switch code.uppercased() {
        case "USD": return "$"
        case "EUR": return "€"
        case "GBP": return "£"
        case "JPY": return "¥"
        case "CNY": return "¥"
        case "AUD": return "A$"
        case "CAD": return "C$"
        case "CHF": return "Fr"
        case "HKD": return "HK$"
        case "SGD": return "S$"
        case "KRW": return "₩"
        case "TWD": return "NT$"
        case "INR": return "₹"
        case "BRL": return "R$"
        case "MXN": return "MX$"
        default: return code
        }
    }

    private func formatWithCommas(_ n: Int) -> String {
        FormatterCache.shared.formatNumber(
            NSNumber(value: n),
            minFractionDigits: 0,
            maxFractionDigits: 0
        ) ?? String(n)
    }
}
