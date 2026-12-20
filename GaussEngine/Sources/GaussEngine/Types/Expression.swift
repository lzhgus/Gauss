/// An AST node representing a parsed expression.
public indirect enum Expression: Equatable {
    /// A literal value (number, currency, etc.).
    case literal(Value)

    /// A binary arithmetic or bitwise operation.
    case arithmetic(Expression, Operator, Expression)

    /// Negation of an expression.
    case unaryMinus(Expression)

    /// `20% of $150` — percentage of a value.
    case percentOf(Double, Expression)

    /// `15% on $20` — add a percentage on top.
    case percentOn(Double, Expression)

    /// `20% off $50` — subtract a percentage.
    case percentOff(Double, Expression)

    /// `20% of what is 30cm` — reverse percentage lookup.
    case percentOfWhatIs(Double, Expression)

    /// `20% on what is 120` — reverse percentage on lookup: Y / (1 + X/100).
    case percentOnWhatIs(Double, Expression)

    /// `20% off what is 80` — reverse percentage off lookup: Y / (1 - X/100).
    case percentOffWhatIs(Double, Expression)

    /// `75 is what % of 600` or `75 as a % of 600` — what percentage is X of Y.
    case whatPercentOf(Expression, Expression)

    /// `120 as a % on 100` — percentage increase from B to A: ((A - B) / B) * 100.
    case asPercentOn(Expression, Expression)

    /// `80 as a % off 100` — percentage decrease from B to A: ((B - A) / B) * 100.
    case asPercentOff(Expression, Expression)

    /// `90 is 10% off what` — reverse percentage off lookup.
    case isPercentOffWhat(Expression, Double)

    /// `random between 2 and 30` — random number in range.
    case randomBetween(Expression, Expression)

    /// `midpoint between 50 and 150` — average of two values.
    case midpointBetween(Expression, Expression)

    /// `March 20 to June 5` — date range producing compound duration.
    case dateRange(Expression, Expression)

    /// `weeks between October 21 and December 2` — difference in a specific time unit.
    case unitBetweenDates(String, Expression, Expression)

    /// Variable-based percentage: `tax on price` where tax is a % variable.
    case dynamicPercentOf(Expression, Expression)
    case dynamicPercentOn(Expression, Expression)
    case dynamicPercentOff(Expression, Expression)

    /// Unit / currency conversion: `expr in km` or `expr to USD`.
    case conversion(Expression, String)

    /// Variable assignment: `price = 100`.
    case assignment(String, Expression)

    /// Compound assignment: `price += 10`.
    case compoundAssignment(String, Operator, Expression)

    /// Function call: `sqrt(144)` or `tax($100)`.
    case functionCall(String, [Expression])

    /// Inline user-defined function: `tax(x) = x * 1.08`, `bmi(w, h) = w / h^2`.
    case functionDefinition(String, [String], Expression)

    /// Reference to a previously defined variable.
    case variableRef(String)

    /// A special aggregate or reference token.
    case specialToken(SpecialToken)

    /// Current time in a target timezone: `time in London`.
    case timeInZone(String)
}

/// Aggregate and reference keywords that evaluate relative to the current context.
public enum SpecialToken: String, Equatable, CaseIterable {
    case sum
    case total
    case grandtotal
    case avg
    case average
    case prev
    // Date literals
    case today
    case tomorrow
    case yesterday
    case now
}

public extension SpecialToken {
    /// Resolves English special tokens (case-insensitive) and Chinese natural-language aliases.
    static func from(identifier name: String) -> SpecialToken? {
        if let direct = SpecialToken(rawValue: name.lowercased()) {
            return direct
        }
        switch name {
        case "总和", "合计": return .sum
        case "平均", "平均值": return .avg
        case "总计": return .grandtotal
        case "今天": return .today
        case "明天": return .tomorrow
        case "昨天": return .yesterday
        case "现在": return .now
        case "上一行": return .prev
        default: return nil
        }
    }
}
