import Foundation

/// Converts values between units within the same category using definitions
/// loaded from units.json and dynamically derived metric/IEC prefixes.
public struct UnitConverter {
    private let definitions: DefinitionLoader

    public init(definitions: DefinitionLoader) {
        self.definitions = definitions
    }

    /// Convert a value from one unit to another within the same category.
    ///
    /// - Parameters:
    ///   - value: The numeric value to convert.
    ///   - fromUnitId: The canonical id of the source unit (e.g., "inch").
    ///   - toVariant: A variant string for the target unit (e.g., "cm").
    ///   - toBaseOverrides: Optional per-unit `toBase` factor overrides (e.g., CSS `px`/`em`/`rem`).
    /// - Returns: A tuple of (convertedValue, targetUnitId, categoryName) or nil if incompatible.
    public func convert(
        _ value: Double,
        fromUnitId: String,
        toVariant: String,
        toBaseOverrides: [String: Double] = [:]
    ) -> (Double, String, String)? {
        // 1. Find source unit and its category
        guard let (fromUnit, fromCategory) = findUnit(byId: fromUnitId) else { return nil }

        // 2. Find target unit — prefer a matching unit inside the same category first
        //    (e.g. `1 gallon in pt` resolves `pt` as volume `pint`, while `12 pt in px` uses length `point`).
        let toUnit: UnitDefinition
        if let sameCatMatch = findUnitInCategory(fromCategory, variant: toVariant) {
            toUnit = sameCatMatch
        } else if let (foundUnit, foundCategory) = definitions.lookupUnit(variant: toVariant),
                  foundCategory.category == fromCategory.category {
            toUnit = foundUnit
        } else {
            return nil
        }

        // 3. Convert: source → base → target
        let baseValue = convertToBase(value: value, unit: fromUnit, toBaseOverrides: toBaseOverrides)
        let result = convertFromBase(value: baseValue, unit: toUnit, toBaseOverrides: toBaseOverrides)

        return (result, toUnit.id, fromCategory.category)
    }

    /// Convert a value from one unit to another, both given by canonical id.
    ///
    /// - Returns: The converted value, or nil if either unit id is unknown or they belong to different categories.
    public func convert(
        _ value: Double,
        fromUnitId: String,
        toUnitId: String,
        toBaseOverrides: [String: Double] = [:]
    ) -> Double? {
        guard let (fromUnit, fromCategory) = findUnit(byId: fromUnitId),
              let (toUnit, toCategory) = findUnit(byId: toUnitId),
              fromCategory.category == toCategory.category else { return nil }
        let baseValue = convertToBase(value: value, unit: fromUnit, toBaseOverrides: toBaseOverrides)
        return convertFromBase(value: baseValue, unit: toUnit, toBaseOverrides: toBaseOverrides)
    }

    // MARK: - Private Helpers

    /// Find a unit by its canonical id across all definitions (including dynamically derived units).
    private func findUnit(byId id: String) -> (UnitDefinition, UnitCategory)? {
        definitions.unitsById[id]
    }

    private func findUnitInCategory(_ category: UnitCategory, variant: String) -> UnitDefinition? {
        // Exact-case match first
        for unit in category.units {
            if unit.variants.contains(variant) {
                return unit
            }
        }
        // Case-insensitive match
        let lower = variant.lowercased()
        for unit in category.units {
            if unit.variants.contains(where: { $0.lowercased() == lower }) {
                return unit
            }
        }
        return nil
    }

    /// Convert a value to the base unit of its category.
    private func convertToBase(value: Double, unit: UnitDefinition, toBaseOverrides: [String: Double]) -> Double {
        if let overrideFactor = toBaseOverrides[unit.id] {
            return value * overrideFactor
        }
        if let toBase = unit.toBase {
            return value * toBase
        }
        if let formula = unit.toBaseFormula {
            return evaluateFormula(formula, value: value)
        }
        return value
    }

    /// Convert a value from the base unit to the target unit.
    private func convertFromBase(value: Double, unit: UnitDefinition, toBaseOverrides: [String: Double]) -> Double {
        if let overrideFactor = toBaseOverrides[unit.id], overrideFactor != 0 {
            return value / overrideFactor
        }
        if let toBase = unit.toBase {
            return value / toBase
        }
        if let formula = unit.fromBaseFormula {
            return evaluateFormula(formula, value: value)
        }
        return value
    }

    /// Evaluate a simple formula string, replacing "value" with the given number.
    /// Supports: +, -, *, /, parentheses, and numeric literals.
    private func evaluateFormula(_ formula: String, value: Double) -> Double {
        let substituted = formula.replacingOccurrences(of: "value", with: String(value))
        var parser = FormulaParser(input: substituted)
        return parser.parseExpression()
    }
}

// MARK: - Simple Formula Parser

/// A minimal expression parser for unit conversion formulas.
/// Supports: +, -, *, /, parentheses, and decimal numbers (including negative).
private struct FormulaParser {
    private let chars: [Character]
    private var pos: Int

    init(input: String) {
        self.chars = Array(input)
        self.pos = 0
    }

    mutating func parseExpression() -> Double {
        var result = parseTerm()
        skipWhitespace()
        while pos < chars.count {
            skipWhitespace()
            guard pos < chars.count else { break }
            if chars[pos] == "+" {
                pos += 1
                result += parseTerm()
            } else if chars[pos] == "-" {
                pos += 1
                result -= parseTerm()
            } else {
                break
            }
        }
        return result
    }

    private mutating func parseTerm() -> Double {
        var result = parseFactor()
        skipWhitespace()
        while pos < chars.count {
            skipWhitespace()
            guard pos < chars.count else { break }
            if chars[pos] == "*" {
                pos += 1
                result *= parseFactor()
            } else if chars[pos] == "/" {
                pos += 1
                let divisor = parseFactor()
                if divisor != 0 { result /= divisor }
            } else {
                break
            }
        }
        return result
    }

    private mutating func parseFactor() -> Double {
        skipWhitespace()
        guard pos < chars.count else { return 0 }

        if chars[pos] == "-" {
            pos += 1
            return -parseFactor()
        }

        if chars[pos] == "(" {
            pos += 1
            let result = parseExpression()
            skipWhitespace()
            if pos < chars.count && chars[pos] == ")" {
                pos += 1
            }
            return result
        }

        return parseNumber()
    }

    private mutating func parseNumber() -> Double {
        skipWhitespace()
        var str = ""
        while pos < chars.count && (chars[pos].isNumber || chars[pos] == "." || chars[pos] == "e" || chars[pos] == "E"
            || ((chars[pos] == "-" || chars[pos] == "+") && !str.isEmpty && (str.last == "e" || str.last == "E"))) {
            str.append(chars[pos])
            pos += 1
        }
        return Double(str) ?? 0
    }

    private mutating func skipWhitespace() {
        while pos < chars.count && chars[pos].isWhitespace {
            pos += 1
        }
    }
}
