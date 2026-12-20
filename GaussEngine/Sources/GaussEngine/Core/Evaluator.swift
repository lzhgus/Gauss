import Foundation

/// High-precision base-10 arithmetic helpers backed by Foundation `Decimal`.
/// Eliminates common IEEE-754 binary floating-point artifacts (e.g. `0.1 + 0.2`, `19.99 * 100`)
/// while transparently falling back to `Double` for non-finite values or Decimal range overflow.
enum DecimalMath {
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    static func decimal(from value: Double) -> Decimal? {
        guard value.isFinite else { return nil }
        if value == 0 { return Decimal(0) }
        return Decimal(string: String(value), locale: posixLocale)
    }

    static func double(from decimal: Decimal) -> Double? {
        guard !decimal.isNaN else { return nil }
        if decimal == 0 { return 0.0 }
        guard let result = Double("\(decimal)"), result.isFinite else { return nil }
        return result == 0 ? 0.0 : result
    }

    static func add(_ lhs: Double, _ rhs: Double) -> Double {
        guard var dl = decimal(from: lhs), var dr = decimal(from: rhs) else {
            return lhs + rhs
        }
        var res = Decimal()
        let err = NSDecimalAdd(&res, &dl, &dr, .plain)
        guard err == .noError || err == .lossOfPrecision, let out = double(from: res) else {
            return lhs + rhs
        }
        return out
    }

    static func subtract(_ lhs: Double, _ rhs: Double) -> Double {
        guard var dl = decimal(from: lhs), var dr = decimal(from: rhs) else {
            return lhs - rhs
        }
        var res = Decimal()
        let err = NSDecimalSubtract(&res, &dl, &dr, .plain)
        guard err == .noError || err == .lossOfPrecision, let out = double(from: res) else {
            return lhs - rhs
        }
        return out
    }

    static func multiply(_ lhs: Double, _ rhs: Double) -> Double {
        guard var dl = decimal(from: lhs), var dr = decimal(from: rhs) else {
            return lhs * rhs
        }
        var res = Decimal()
        let err = NSDecimalMultiply(&res, &dl, &dr, .plain)
        guard err == .noError || err == .lossOfPrecision, let out = double(from: res) else {
            return lhs * rhs
        }
        return out
    }

    static func divide(_ lhs: Double, _ rhs: Double) -> Double {
        guard rhs != 0 else {
            return lhs >= 0 ? Double.infinity : -Double.infinity
        }
        guard var dl = decimal(from: lhs), var dr = decimal(from: rhs) else {
            return lhs / rhs
        }
        var res = Decimal()
        let err = NSDecimalDivide(&res, &dl, &dr, .plain)
        guard err == .noError || err == .lossOfPrecision, let out = double(from: res) else {
            return lhs / rhs
        }
        return out
    }

    static func sum(_ values: [Double]) -> Double {
        var acc = Decimal(0)
        for v in values {
            guard var dv = decimal(from: v) else {
                return values.reduce(0, +)
            }
            var next = Decimal()
            let err = NSDecimalAdd(&next, &acc, &dv, .plain)
            guard err == .noError || err == .lossOfPrecision else {
                return values.reduce(0, +)
            }
            acc = next
        }
        return double(from: acc) ?? values.reduce(0, +)
    }
}

/// Computes a ``Value`` result from an ``Expression`` AST node.
///
/// This is the third and final stage of the GaussEngine pipeline:
///   raw string -> Tokenizer -> [Token] -> Matcher -> Expression -> **Evaluator** -> Value
public struct Evaluator {
    /// Maximum call depth for inline user-defined functions before returning `.circular`.
    public static let maxFunctionCallDepth = 16

    private let definitions: DefinitionLoader
    private let unitConverter: UnitConverter
    private let currencyConverter: CurrencyConverter
    private let colorConverter: ColorConverter
    private let base64Converter: Base64Converter
    private let timestampConverter: TimestampConverter

    public init(definitions: DefinitionLoader, currencyConverter: CurrencyConverter = CurrencyConverter()) {
        self.definitions = definitions
        self.unitConverter = UnitConverter(definitions: definitions)
        self.currencyConverter = currencyConverter
        self.colorConverter = ColorConverter()
        self.base64Converter = Base64Converter()
        self.timestampConverter = TimestampConverter()
    }

    /// Evaluate an expression AST node in the given context, producing a Value.
    public func evaluate(_ expression: Expression, context: Context) -> Value {
        switch expression {
        case .literal(let value):
            return value

        case .arithmetic(let left, let op, let right):
            let l = evaluate(left, context: context)
            if l == .circular { return .circular }
            let r = evaluate(right, context: context)
            if r == .circular { return .circular }
            return evaluateArithmetic(l, op, r, context: context)

        case .unaryMinus(let expr):
            let val = evaluate(expr, context: context)
            return negateValue(val)

        case .assignment(let name, let expr):
            let value = evaluate(expr, context: context)
            context.setVariable(name, value)
            return value

        case .compoundAssignment(let name, let op, let expr):
            let current = context.getVariable(name) ?? .number(0)
            let delta = evaluate(expr, context: context)
            let result = evaluateArithmetic(current, op, delta, context: context)
            context.setVariable(name, result)
            return result

        case .percentOf(let pct, let expr):
            let base = evaluate(expr, context: context)
            return applyPercent(percent: pct, to: base, mode: .of)

        case .percentOn(let pct, let expr):
            let base = evaluate(expr, context: context)
            return applyPercent(percent: pct, to: base, mode: .on)

        case .percentOff(let pct, let expr):
            let base = evaluate(expr, context: context)
            return applyPercent(percent: pct, to: base, mode: .off)

        case .conversion(let expr, let target):
            let source = evaluate(expr, context: context)
            return convert(source, to: target, context: context)

        case .functionDefinition(let name, let params, let body):
            context.setFunction(name, parameters: params, body: body)
            return .undefined

        case .functionCall(let name, let args):
            var evaluatedArgs: [Value] = []
            evaluatedArgs.reserveCapacity(args.count)
            for arg in args {
                let val = evaluate(arg, context: context)
                if val == .circular {
                    return .circular
                }
                evaluatedArgs.append(val)
            }
            if let userFn = context.getFunction(name) {
                return evaluateUserFunction(userFn, args: evaluatedArgs, context: context)
            }
            return evaluateFunction(name, args: evaluatedArgs)

        case .variableRef(let name):
            if let value = context.getVariable(name) {
                return value
            }
            switch name.lowercased() {
            case "pi":
                return .number(.pi)
            case "e":
                return .number(M_E)
            default:
                return .undefined
            }

        case .specialToken(let token):
            switch token {
            case .sum, .total:
                return context.sum { amount(of: $0, in: $1, context: context) }
            case .grandtotal:
                return context.grandTotal { amount(of: $0, in: $1, context: context) }
            case .avg, .average:
                return context.avg { amount(of: $0, in: $1, context: context) }
            case .prev:
                return context.prev ?? .undefined
            case .today:
                return .date(Calendar.current.startOfDay(for: Date()))
            case .tomorrow:
                let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: Date())!
                return .date(Calendar.current.startOfDay(for: tomorrow))
            case .yesterday:
                let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: Date())!
                return .date(Calendar.current.startOfDay(for: yesterday))
            case .now:
                return .date(Date())
            }

        case .timeInZone(let target):
            if let formatted = TimeZoneConverter.formatTime(Date(), in: target) {
                return .string(formatted)
            }
            return .undefined

        case .percentOfWhatIs(let pct, let expr):
            // X% of what is Y -> Y / (X/100)
            let val = evaluate(expr, context: context)
            if val == .circular { return .circular }
            guard let n = val.numericValue, pct != 0 else { return .undefined }
            let result = DecimalMath.divide(n, DecimalMath.divide(pct, 100.0))
            return preserveType(result, from: val)

        case .percentOnWhatIs(let pct, let expr):
            // X% on what is Y -> Y / (1 + X/100)
            let val = evaluate(expr, context: context)
            if val == .circular { return .circular }
            guard let n = val.numericValue else { return .undefined }
            let divisor = DecimalMath.add(1.0, DecimalMath.divide(pct, 100.0))
            guard divisor != 0 else { return .undefined }
            return preserveType(DecimalMath.divide(n, divisor), from: val)

        case .percentOffWhatIs(let pct, let expr):
            // X% off what is Y -> Y / (1 - X/100)
            let val = evaluate(expr, context: context)
            if val == .circular { return .circular }
            guard let n = val.numericValue else { return .undefined }
            let divisor = DecimalMath.subtract(1.0, DecimalMath.divide(pct, 100.0))
            guard divisor != 0 else { return .undefined }
            return preserveType(DecimalMath.divide(n, divisor), from: val)

        case .whatPercentOf(let xExpr, let yExpr):
            // X is what % of Y / X as [a] % of Y -> (X / Y) * 100
            let xVal = evaluate(xExpr, context: context)
            if xVal == .circular { return .circular }
            let yVal = evaluate(yExpr, context: context)
            if yVal == .circular { return .circular }
            guard let (x, y) = comparablePair(xVal, yVal), y != 0 else { return .undefined }
            let pct = DecimalMath.multiply(DecimalMath.divide(x, y), 100.0)
            guard !pct.isNaN else { return .undefined }
            return .percentage(pct == 0 ? 0.0 : pct)

        case .asPercentOn(let aExpr, let bExpr):
            // A as [a] % on B -> ((A - B) / B) * 100
            let aVal = evaluate(aExpr, context: context)
            if aVal == .circular { return .circular }
            let bVal = evaluate(bExpr, context: context)
            if bVal == .circular { return .circular }
            guard let (a, b) = comparablePair(aVal, bVal), b != 0 else { return .undefined }
            let pct = DecimalMath.multiply(DecimalMath.divide(DecimalMath.subtract(a, b), b), 100.0)
            guard !pct.isNaN else { return .undefined }
            return .percentage(pct == 0 ? 0.0 : pct)

        case .asPercentOff(let aExpr, let bExpr):
            // A as [a] % off B -> ((B - A) / B) * 100
            let aVal = evaluate(aExpr, context: context)
            if aVal == .circular { return .circular }
            let bVal = evaluate(bExpr, context: context)
            if bVal == .circular { return .circular }
            guard let (a, b) = comparablePair(aVal, bVal), b != 0 else { return .undefined }
            let pct = DecimalMath.multiply(DecimalMath.divide(DecimalMath.subtract(b, a), b), 100.0)
            guard !pct.isNaN else { return .undefined }
            return .percentage(pct == 0 ? 0.0 : pct)

        case .isPercentOffWhat(let resultExpr, let pct):
            // X is Y% off what -> X / (1 - Y/100)
            let val = evaluate(resultExpr, context: context)
            if val == .circular { return .circular }
            guard let n = val.numericValue else { return .undefined }
            let divisor = DecimalMath.subtract(1.0, DecimalMath.divide(pct, 100.0))
            guard divisor != 0 else { return .undefined }
            let result = DecimalMath.divide(n, divisor)
            return preserveType(result, from: val)

        case .randomBetween(let lowExpr, let highExpr):
            let lowVal = evaluate(lowExpr, context: context)
            if lowVal == .circular { return .circular }
            let highVal = evaluate(highExpr, context: context)
            if highVal == .circular { return .circular }
            guard let low = lowVal.numericValue, let high = highVal.numericValue,
                  let lo = safeInt(from: min(low, high)),
                  let hi = safeInt(from: max(low, high)),
                  lo <= hi else { return .undefined }
            return .number(Double(Int.random(in: lo...hi)))

        case .midpointBetween(let aExpr, let bExpr):
            let aVal = evaluate(aExpr, context: context)
            if aVal == .circular { return .circular }
            let bVal = evaluate(bExpr, context: context)
            if bVal == .circular { return .circular }
            guard let a = aVal.numericValue, let b = bVal.numericValue else { return .undefined }
            let result = (a + b) / 2.0
            return preserveType(result, from: aVal)

        case .dateRange(let startExpr, let endExpr):
            let startVal = evaluate(startExpr, context: context)
            if startVal == .circular { return .circular }
            let endVal = evaluate(endExpr, context: context)
            if endVal == .circular { return .circular }
            guard case .date(let startDate) = startVal,
                  case .date(let endDate) = endVal else { return .undefined }
            return computeDateDifference(from: startDate, to: endDate)

        case .unitBetweenDates(let unitName, let aExpr, let bExpr):
            let aVal = evaluate(aExpr, context: context)
            if aVal == .circular { return .circular }
            let bVal = evaluate(bExpr, context: context)
            if bVal == .circular { return .circular }
            guard case .date(let dateA) = aVal,
                  case .date(let dateB) = bVal else { return .undefined }
            return computeUnitBetween(unitName: unitName, from: dateA, to: dateB)

        // Dynamic percentage: variable-based (e.g., "tax on price" where tax = 8.5%)
        case .dynamicPercentOf(let pctExpr, let baseExpr):
            let (pctVal, baseVal) = evaluatePercentAndBase(pctExpr, baseExpr, context: context)
            if pctVal == .circular || baseVal == .circular { return .circular }
            guard let pct = pctVal.numericValue else { return .undefined }
            return applyPercent(percent: pct, to: baseVal, mode: .of)

        case .dynamicPercentOn(let pctExpr, let baseExpr):
            let (pctVal, baseVal) = evaluatePercentAndBase(pctExpr, baseExpr, context: context)
            if pctVal == .circular || baseVal == .circular { return .circular }
            guard let pct = pctVal.numericValue else { return .undefined }
            return applyPercent(percent: pct, to: baseVal, mode: .on)

        case .dynamicPercentOff(let pctExpr, let baseExpr):
            let (pctVal, baseVal) = evaluatePercentAndBase(pctExpr, baseExpr, context: context)
            if pctVal == .circular || baseVal == .circular { return .circular }
            guard let pct = pctVal.numericValue else { return .undefined }
            return applyPercent(percent: pct, to: baseVal, mode: .off)
        }
    }

    // MARK: - Arithmetic

    /// Evaluate a binary arithmetic operation on two values.
    private func evaluateArithmetic(_ left: Value, _ op: Operator, _ right: Value, context: Context) -> Value {
        if left == .circular || right == .circular {
            return .circular
        }

        // Check division by zero first
        if op == .divide, let r = right.numericValue, r == 0 {
            if let l = left.numericValue {
                return .infinity(l < 0)
            }
            return .infinity(false)
        }

        switch (left, right) {

        // number op number
        case (.number(let l), .number(let r)):
            return wrapResult(applyOp(l, op, r))

        // currency op currency (different codes: the right operand is converted into the left currency)
        case (.currency(let l, let lCode), .currency(let r, let rCode)):
            if lCode == rCode {
                return wrapResult(applyOp(l, op, r), asCurrency: lCode)
            }
            guard let converted = currencyConverter.convert(r, from: rCode, to: lCode) else { return .undefined }
            return wrapResult(applyOp(l, op, converted), asCurrency: lCode)

        // currency op number
        case (.currency(let l, let code), .number(let r)):
            return wrapResult(applyOp(l, op, r), asCurrency: code)

        // number op currency
        case (.number(let l), .currency(let r, let code)):
            return wrapResult(applyOp(l, op, r), asCurrency: code)

        // unit op unit (same category; different units: the right operand is converted into the left unit)
        case (.unit(let l, let lId, let lCat), .unit(let r, let rId, let rCat)):
            if lCat == rCat {
                if lId == rId {
                    return wrapResult(applyOp(l, op, r), asUnit: lId, category: lCat)
                }
                let overrides = lCat == "length" ? cssToBaseOverrides(context: context) : [:]
                guard var converted = unitConverter.convert(r, fromUnitId: rId, toUnitId: lId, toBaseOverrides: overrides) else { return .undefined }
                // A temperature on the right is a difference ("20 °C + 5 K" is 25 °C), so the
                // scale offset between the two units is dropped.
                if lCat == "temperature", let zero = unitConverter.convert(0, fromUnitId: rId, toUnitId: lId) {
                    converted -= zero
                }
                return wrapResult(applyOp(l, op, converted), asUnit: lId, category: lCat)
            }
            return wrapResult(applyOp(l, op, r))

        // unit op number
        case (.unit(let l, let id, let cat), .number(let r)):
            return wrapResult(applyOp(l, op, r), asUnit: id, category: cat)

        // number op unit
        case (.number(let l), .unit(let r, let id, let cat)):
            return wrapResult(applyOp(l, op, r), asUnit: id, category: cat)

        // number/currency +/- percentage → percentage of the number
        // e.g., 45 - 20% = 45 * (1 - 0.20) = 36
        //        45 + 20% = 45 * (1 + 0.20) = 54
        //        45 * 20% = 45 * 0.20 = 9
        //        45 / 20% = 45 / 0.20 = 225
        case (.number(let l), .percentage(let r)):
            return .number(applyPercentArithmetic(l, op, r))
        case (.percentage(let l), .number(let r)):
            if op == .multiply || op == .divide {
                return .number(applyPercentArithmetic(r, op, l))
            }
            return .percentage(applyOp(l, op, r))
        case (.currency(let l, let code), .percentage(let r)):
            return .currency(applyPercentArithmetic(l, op, r), code)
        case (.percentage(let l), .currency(let r, let code)):
            if op == .multiply || op == .divide {
                return .currency(applyPercentArithmetic(r, op, l), code)
            }
            return .currency(applyOp(l, op, r), code)
        case (.unit(let l, let id, let cat), .percentage(let r)):
            return .unit(applyPercentArithmetic(l, op, r), id, cat)

        // date + time unit  or  date - time unit
        case (.date(let d), .unit(let v, let unitId, let cat)) where cat == "time":
            // Special handling for workdays (skip weekends)
            if unitId == "workday" {
                guard let days = safeInt(from: v), abs(days) <= 1_000_000 else { return .undefined }
                if op == .add {
                    return .date(addWorkdays(days, to: d))
                } else if op == .subtract {
                    return .date(addWorkdays(-days, to: d))
                }
                return .undefined
            }
            let seconds = secondsFromTimeUnit(v, unitId: unitId)
            if op == .add {
                let newDate = d.addingTimeInterval(seconds)
                return .date(newDate)
            } else if op == .subtract {
                let newDate = d.addingTimeInterval(-seconds)
                return .date(newDate)
            }
            return .undefined

        // date + number (treated as days)
        case (.date(let d), .number(let days)):
            let seconds = days * 86400
            if op == .add {
                return .date(d.addingTimeInterval(seconds))
            } else if op == .subtract {
                return .date(d.addingTimeInterval(-seconds))
            }
            return .undefined

        // date - date = number of days
        case (.date(let d1), .date(let d2)):
            if op == .subtract {
                let diff = d1.timeIntervalSince(d2)
                return .number(diff / 86400)
            }
            return .undefined

        // infinity handling
        case (.infinity, _), (_, .infinity):
            return handleInfinityArithmetic(left, op, right)

        default:
            // Try numeric fallback
            if let l = left.numericValue, let r = right.numericValue {
                return wrapResult(applyOp(l, op, r))
            }
            return .undefined
        }
    }

    /// Safely converts a finite `Double` within `Int` bounds (truncating toward zero),
    /// returning `nil` for `NaN`, `±∞`, or out-of-range values to prevent Swift runtime traps.
    private func safeInt(from value: Double) -> Int? {
        guard value.isFinite else { return nil }
        return Int(exactly: value.rounded(.towardZero))
    }

    /// Wrap a Double result, mapping NaN to .undefined, infinity to .infinity(Bool), and -0.0 to 0.0.
    private func wrapResult(_ result: Double) -> Value {
        if result.isNaN { return .undefined }
        if result == .infinity { return .infinity(false) }
        if result == -.infinity { return .infinity(true) }
        return .number(result == 0 ? 0.0 : result)
    }

    private func wrapResult(_ result: Double, asCurrency code: String) -> Value {
        if result.isNaN { return .undefined }
        if result == .infinity { return .infinity(false) }
        if result == -.infinity { return .infinity(true) }
        return .currency(result == 0 ? 0.0 : result, code)
    }

    private func wrapResult(_ result: Double, asUnit id: String, category: String) -> Value {
        if result.isNaN { return .undefined }
        if result == .infinity { return .infinity(false) }
        if result == -.infinity { return .infinity(true) }
        return .unit(result == 0 ? 0.0 : result, id, category)
    }

    /// Apply percentage in arithmetic context using exact Decimal math:
    /// base + pct% = base * (1 + pct/100)
    /// base - pct% = base * (1 - pct/100)
    /// base * pct% = base * (pct/100)
    /// base / pct% = base / (pct/100)
    private func applyPercentArithmetic(_ base: Double, _ op: Operator, _ pct: Double) -> Double {
        let fraction = DecimalMath.divide(pct, 100.0)
        switch op {
        case .add:
            return DecimalMath.multiply(base, DecimalMath.add(1.0, fraction))
        case .subtract:
            return DecimalMath.multiply(base, DecimalMath.subtract(1.0, fraction))
        case .multiply:
            return DecimalMath.multiply(base, fraction)
        case .divide:
            guard fraction != 0 else { return base >= 0 ? Double.infinity : -Double.infinity }
            return DecimalMath.divide(base, fraction)
        default:
            return applyOp(base, op, pct)
        }
    }

    private func applyOp(_ l: Double, _ op: Operator, _ r: Double) -> Double {
        switch op {
        case .add:
            return DecimalMath.add(l, r)
        case .subtract:
            return DecimalMath.subtract(l, r)
        case .multiply:
            return DecimalMath.multiply(l, r)
        case .divide:
            guard r != 0 else {
                // Will be handled by the caller for proper infinity wrapping
                return l >= 0 ? Double.infinity : -Double.infinity
            }
            return DecimalMath.divide(l, r)
        case .power:
            return pow(l, r)
        case .mod:
            guard r != 0 else { return .nan }
            return l.truncatingRemainder(dividingBy: r)
        case .band:
            guard let il = safeInt(from: l), let ir = safeInt(from: r) else { return .nan }
            return Double(il & ir)
        case .bor:
            guard let il = safeInt(from: l), let ir = safeInt(from: r) else { return .nan }
            return Double(il | ir)
        case .bxor:
            guard let il = safeInt(from: l), let ir = safeInt(from: r) else { return .nan }
            return Double(il ^ ir)
        case .lshift:
            guard let il = safeInt(from: l), let ir = safeInt(from: r) else { return .nan }
            return Double(il << ir)
        case .rshift:
            guard let il = safeInt(from: l), let ir = safeInt(from: r) else { return .nan }
            return Double(il >> ir)
        }
    }

    /// Handle infinity in arithmetic. Simplified handling.
    private func handleInfinityArithmetic(_ left: Value, _ op: Operator, _ right: Value) -> Value {
        // Basic infinity propagation
        switch (left, right) {
        case (.infinity(let neg), _):
            if op == .multiply || op == .divide {
                if let r = right.numericValue, r < 0 { return .infinity(!neg) }
            }
            return .infinity(neg)
        case (_, .infinity(let neg)):
            if op == .multiply {
                if let l = left.numericValue, l < 0 { return .infinity(!neg) }
            }
            return .infinity(neg)
        default:
            return .infinity(false)
        }
    }

    // MARK: - Negation

    /// Negate a value, normalizing -0.0 to 0.0.
    private func negateValue(_ val: Value) -> Value {
        switch val {
        case .number(let v):
            let neg = -v
            return .number(neg == 0 ? 0.0 : neg)
        case .currency(let v, let code):
            let neg = -v
            return .currency(neg == 0 ? 0.0 : neg, code)
        case .unit(let v, let id, let cat):
            let neg = -v
            return .unit(neg == 0 ? 0.0 : neg, id, cat)
        case .percentage(let v):
            let neg = -v
            return .percentage(neg == 0 ? 0.0 : neg)
        case .infinity(let isNeg):
            return .infinity(!isNeg)
        default:
            return val
        }
    }

    // MARK: - Percentage Application

    private enum PercentMode {
        case of   // X% of Y -> Y * X
        case on   // X% on Y -> Y + Y * X
        case off  // X% off Y -> Y - Y * X
    }

    private func applyPercent(percent pct: Double, to base: Value, mode: PercentMode) -> Value {
        if base == .circular { return .circular }
        guard let baseNum = base.numericValue else { return .undefined }

        let fraction = DecimalMath.divide(pct, 100.0)
        let amount = DecimalMath.multiply(baseNum, fraction)
        let result: Double
        switch mode {
        case .of:
            result = amount
        case .on:
            result = DecimalMath.add(baseNum, amount)
        case .off:
            result = DecimalMath.subtract(baseNum, amount)
        }

        return preserveType(result, from: base)
    }

    /// Evaluates the operands of `A of B` / `A on B` / `A off B`, returning (percentage, base).
    /// The percentage may come first (`discount off total`) or last (`price off 10%`):
    /// when only B is a percentage, B is the percentage and A the base.
    private func evaluatePercentAndBase(_ aExpr: Expression, _ bExpr: Expression, context: Context) -> (Value, Value) {
        let a = evaluate(aExpr, context: context)
        if a == .circular { return (.circular, .undefined) }
        let b = evaluate(bExpr, context: context)
        if b == .circular { return (.circular, .undefined) }
        switch (a, b) {
        case (.percentage, _):
            return (a, b)
        case (_, .percentage):
            return (b, a)
        default:
            return (a, b)
        }
    }

    // MARK: - Type Preservation

    /// Creates a new Value with the given numeric result, preserving the type of the source.
    private func preserveType(_ result: Double, from source: Value) -> Value {
        if result.isNaN { return .undefined }
        if result == .infinity { return .infinity(false) }
        if result == -.infinity { return .infinity(true) }
        let normalized = result == 0 ? 0.0 : result
        switch source {
        case .currency(_, let code):
            return .currency(normalized, code)
        case .unit(_, let id, let cat):
            return .unit(normalized, id, cat)
        default:
            return .number(normalized)
        }
    }

    // MARK: - CSS Dynamic Variable Overrides

    /// Computes dynamic `toBase` (in meters) overrides for CSS units (`pixel`, `em`, `rem`)
    /// when the document defines variables `ppi`/`dpi`, `em`, or `rem`.
    private func cssToBaseOverrides(context: Context) -> [String: Double] {
        let ppiVar = context.getVariable("ppi") ?? context.getVariable("dpi")
        let emVar = context.getVariable("em")
        let remVar = context.getVariable("rem")

        guard ppiVar != nil || emVar != nil || remVar != nil else {
            return [:]
        }

        let effectivePPI: Double
        if let ppi = ppiVar?.numericValue, ppi > 0 {
            effectivePPI = ppi
        } else {
            effectivePPI = 96.0
        }
        let pxToMeter = 0.0254 / effectivePPI

        var overrides: [String: Double] = [
            "pixel": pxToMeter,
            "em": 16.0 * pxToMeter,
            "rem": 16.0 * pxToMeter,
        ]

        if let emVal = emVar, let meters = lengthVariableInMeters(emVal, pxToMeter: pxToMeter) {
            overrides["em"] = meters
        }
        if let remVal = remVar, let meters = lengthVariableInMeters(remVal, pxToMeter: pxToMeter) {
            overrides["rem"] = meters
        }

        return overrides
    }

    private func lengthVariableInMeters(_ value: Value, pxToMeter: Double) -> Double? {
        switch value {
        case .unit(let v, "pixel", _) where v > 0:
            return v * pxToMeter
        case .unit(let v, let unitId, "length") where v > 0:
            return unitConverter.convert(v, fromUnitId: unitId, toUnitId: "meter", toBaseOverrides: ["pixel": pxToMeter])
        case .number(let v) where v > 0:
            // Bare number assigned to `em = 14` or `rem = 18` is interpreted as px
            return v * pxToMeter
        default:
            return nil
        }
    }

    // MARK: - Conversion

    /// Convert a source value to a target unit, currency, or timezone.
    private func convert(_ source: Value, to target: String, context: Context) -> Value {
        if source == .circular { return .circular }
        let targetUpper = target.uppercased()
        let targetLower = target.lowercased()

        switch source {
        // Currency conversion: $100 in EUR / $9 in Euro
        case .currency(let amount, let fromCode):
            // Resolve target to a currency code: check direct code match first,
            // then fall back to variant lookup (handles "Euro", "euro", "euros", etc.)
            let resolvedCode: String?
            if definitions.currencyByCode[targetUpper] != nil {
                resolvedCode = targetUpper
            } else if let currencyDef = definitions.currencyByVariant[targetLower] {
                resolvedCode = currencyDef.code
            } else {
                resolvedCode = nil
            }
            if let toCode = resolvedCode {
                if let converted = currencyConverter.convert(amount, from: fromCode, to: toCode) {
                    return .currency(converted, toCode)
                }
            }
            return .undefined

        // Unit conversion: 5 inches in cm / 16 px in em / 1 in in px
        case .unit(let value, let fromId, let fromCat):
            let overrides = fromCat == "length" ? cssToBaseOverrides(context: context) : [:]
            if let (convertedVal, toId, category) = unitConverter.convert(
                value,
                fromUnitId: fromId,
                toVariant: target,
                toBaseOverrides: overrides
            ) {
                return .unit(convertedVal, toId, category)
            }
            return .undefined

        // Plain number — base conversion, timestamp to date conversion, scientific notation
        case .number(let n):
            switch targetLower {
            case "hex", "hexadecimal":
                return formatIntegerBase(n, radix: 16, prefix: "0x", uppercase: true)
            case "bin", "binary":
                return formatIntegerBase(n, radix: 2, prefix: "0b")
            case "oct", "octal":
                return formatIntegerBase(n, radix: 8, prefix: "0o")
            case "dec", "decimal":
                return .number(n)
            case "date", "datetime":
                let date = timestampConverter.toDate(n)
                return .date(date)
            case "sci", "scientific":
                // Format as scientific notation string
                let formatted = String(format: "%e", n)
                return .string(formatted)
            default:
                break
            }
            // Try to interpret as unit conversion if target is a known unit
            if let (_, _) = definitions.unitsByVariant[targetLower] {
                // This would need a source unit context — just return undefined
                return .undefined
            }
            // Try currency conversion
            if let _ = definitions.currencyByCode[targetUpper] {
                return .undefined
            }
            return .undefined

        // Color conversion
        case .color(let colorValue):
            switch targetLower {
            case "rgb":
                if let result = colorConverter.toRgb(colorValue) {
                    return .color(result)
                }
                return .undefined
            case "hex":
                if let result = colorConverter.toHex(colorValue) {
                    return .color(result)
                }
                return .undefined
            case "hsl":
                if let result = colorConverter.toHsl(colorValue) {
                    return .color(result)
                }
                return .undefined
            default:
                return .undefined
            }

        // String conversions: base64 encode, and date from unix
        case .string(let s):
            switch targetLower {
            case "base64":
                if let encoded = base64Converter.encode(s) {
                    return .string(encoded)
                }
                return .undefined
            case "frombase64", "decoded":
                if let decoded = base64Converter.decode(s) {
                    return .string(decoded)
                }
                return .undefined
            default:
                return .undefined
            }

        // Date to unix timestamp or target timezone (e.g. "now in Tokyo")
        case .date(let d):
            if targetLower == "unix" || targetLower == "timestamp" {
                let ts = timestampConverter.toUnix(d)
                return .number(ts)
            }
            if let formatted = TimeZoneConverter.formatTime(d, in: target) {
                return .string(formatted)
            }
            return .undefined

        default:
            return .undefined
        }
    }

    /// Formats a finite number within `Int` range in the given radix with prefix.
    /// Returns `.undefined` when non-finite or outside `Int` range.
    private func formatIntegerBase(_ n: Double, radix: Int, prefix: String, uppercase: Bool = false) -> Value {
        guard n.isFinite, let intVal = Int(exactly: n.rounded(.towardZero)) else {
            return .undefined
        }
        let digits = String(intVal.magnitude, radix: radix, uppercase: uppercase)
        return .string(intVal < 0 ? "-\(prefix)\(digits)" : "\(prefix)\(digits)")
    }

    /// Converts two values to a comparable numeric pair, normalizing matching currencies/units.
    private func comparablePair(_ a: Value, _ b: Value) -> (Double, Double)? {
        switch (a, b) {
        case (.currency(_, let aCode), .currency(let bAmt, let bCode)) where aCode != bCode:
            guard let convertedA = amount(of: a, in: b) else { return nil }
            return (convertedA, bAmt)
        case (.unit(_, let aId, let aCat), .unit(let bAmt, let bId, let bCat)) where aCat == bCat && aId != bId:
            guard let convertedA = amount(of: a, in: b) else { return nil }
            return (convertedA, bAmt)
        default:
            guard let x = a.numericValue, let y = b.numericValue else { return nil }
            return (x, y)
        }
    }

    /// The amount of `value` in the currency or unit of `target`, for aggregating line results.
    /// Returns nil when there is no exchange rate for either currency, a unit id is unknown,
    /// or the two values are not both currencies or both units.
    func amount(of value: Value, in target: Value, context: Context? = nil) -> Double? {
        switch (value, target) {
        case (.currency(let v, let from), .currency(_, let to)):
            return from == to ? v : currencyConverter.convert(v, from: from, to: to)
        case (.unit(let v, let from, let cat), .unit(_, let to, _)):
            if from == to { return v }
            let overrides = (cat == "length" && context != nil) ? cssToBaseOverrides(context: context!) : [:]
            return unitConverter.convert(v, fromUnitId: from, toUnitId: to, toBaseOverrides: overrides)
        default:
            return nil
        }
    }

    // MARK: - Function Evaluation

    /// Evaluate an inline user-defined function with isolated parameter scope and recursion guard.
    private func evaluateUserFunction(_ fn: UserFunction, args: [Value], context: Context) -> Value {
        guard context.callDepth < Self.maxFunctionCallDepth,
              context.consumeFunctionCallBudget() else {
            return .circular
        }
        guard args.count == fn.parameters.count else {
            return .undefined
        }
        var bindings: [String: Value] = [:]
        bindings.reserveCapacity(fn.parameters.count)
        for (param, argVal) in zip(fn.parameters, args) {
            bindings[param] = argVal
        }
        context.pushScope(bindings)
        defer { context.popScope() }
        return evaluate(fn.body, context: context)
    }

    /// Evaluate a built-in math function.
    private func evaluateFunction(_ name: String, args: [Value]) -> Value {
        guard let first = args.first, let x = first.numericValue else { return .undefined }
        let lowerName = name.lowercased()

        switch lowerName {
        // Trigonometric
        case "sin":
            return wrapResult(sin(x))
        case "cos":
            return wrapResult(cos(x))
        case "tan":
            return wrapResult(tan(x))
        case "asin":
            return wrapResult(asin(x))
        case "acos":
            return wrapResult(acos(x))
        case "atan":
            return wrapResult(atan(x))

        // Hyperbolic
        case "sinh":
            return wrapResult(sinh(x))
        case "cosh":
            return wrapResult(cosh(x))
        case "tanh":
            return wrapResult(tanh(x))

        // Root
        case "sqrt":
            return wrapResult(sqrt(x))
        case "cbrt":
            return wrapResult(cbrt(x))

        // Logarithm
        case "log":
            return wrapResult(log10(x))
        case "ln":
            return wrapResult(Foundation.log(x))

        // Rounding
        case "abs":
            return wrapResult(abs(x))
        case "ceil":
            return wrapResult(ceil(x))
        case "floor":
            return wrapResult(floor(x))
        case "round":
            return wrapResult(Foundation.round(x))

        // Factorial
        case "fact":
            guard x.isFinite, x >= 0 else { return .undefined }
            guard x <= 170 else { return .infinity(false) }
            guard let n = safeInt(from: x) else { return .undefined }
            return wrapResult(factorial(n))

        // Root with two args: root(n, x) = x^(1/n)
        case "root":
            if args.count >= 2, let n = args[0].numericValue, let val = args[1].numericValue, n != 0 {
                return wrapResult(pow(val, 1.0 / n))
            }
            // Single arg: same as sqrt
            return wrapResult(sqrt(x))

        default:
            return .undefined
        }
    }

    /// Convert a time-unit value to seconds for date arithmetic.
    /// Uses the unit's toBase factor from definitions (time base = seconds).
    private func secondsFromTimeUnit(_ value: Double, unitId: String) -> TimeInterval {
        if let (unit, cat) = definitions.unitsById[unitId], cat.category == "time", let factor = unit.toBase {
            return value * factor
        }
        // Fallback: assume days
        return value * 86400
    }

    /// Compute factorial iteratively. Returns Double to handle large values.
    private func factorial(_ n: Int) -> Double {
        guard n >= 0 else { return .nan }
        guard n <= 170 else { return .infinity }
        guard n > 1 else { return 1 }
        var result: Double = 1
        for i in 2...n {
            result *= Double(i)
        }
        return result
    }

    // MARK: - Date Difference

    /// Compute the difference between two dates as a compound duration (months, weeks, days).
    private func computeDateDifference(from startDate: Date, to endDate: Date) -> Value {
        let calendar = Calendar.current
        let (earlier, later) = startDate < endDate ? (startDate, endDate) : (endDate, startDate)

        let components = calendar.dateComponents([.month, .day], from: earlier, to: later)
        let totalMonths = components.month ?? 0
        let remainingDays = components.day ?? 0
        let weeks = remainingDays / 7
        let days = remainingDays % 7

        return .dateDifference(totalMonths, weeks, days)
    }

    /// Compute the difference between two dates in a specific time unit.
    private func computeUnitBetween(unitName: String, from dateA: Date, to dateB: Date) -> Value {
        let calendar = Calendar.current
        let (earlier, later) = dateA < dateB ? (dateA, dateB) : (dateB, dateA)

        // Resolve the unit name to a unit ID via definitions
        let lower = unitName.lowercased()
        let unitId: String
        if let (unitDef, _) = definitions.unitsByVariant[lower] {
            unitId = unitDef.id
        } else {
            unitId = lower
        }

        let calendarComponent: Calendar.Component
        switch unitId {
        case "day", "workday":
            calendarComponent = .day
        case "week":
            calendarComponent = .weekOfYear
        case "month":
            calendarComponent = .month
        case "year":
            calendarComponent = .year
        case "hour":
            calendarComponent = .hour
        case "minute":
            calendarComponent = .minute
        case "second":
            calendarComponent = .second
        default:
            // Fallback: compute in days
            calendarComponent = .day
        }

        let diff = calendar.dateComponents([calendarComponent], from: earlier, to: later)
        let value: Int
        switch calendarComponent {
        case .day:           value = diff.day ?? 0
        case .weekOfYear:    value = diff.weekOfYear ?? 0
        case .month:         value = diff.month ?? 0
        case .year:          value = diff.year ?? 0
        case .hour:          value = diff.hour ?? 0
        case .minute:        value = diff.minute ?? 0
        case .second:        value = diff.second ?? 0
        default:             value = 0
        }

        // Return as a duration with the original unit name for display
        let format = unitFormatString(unitId: unitId)
        return .duration(Double(value), format)
    }

    /// Look up the display format string for a unit, falling back to the id itself.
    private func unitFormatString(unitId: String) -> String {
        if let (unit, _) = definitions.unitsById[unitId] {
            return unit.format
        }
        return unitId
    }

    // MARK: - Workday Arithmetic

    /// Add (or subtract) N workdays to a date, skipping weekends (Saturday/Sunday).
    private func addWorkdays(_ count: Int, to date: Date) -> Date {
        let calendar = Calendar.current
        var current = date
        var remaining = abs(count)
        let direction = count >= 0 ? 1 : -1

        while remaining > 0 {
            current = calendar.date(byAdding: .day, value: direction, to: current)!
            let weekday = calendar.component(.weekday, from: current)
            // weekday: 1 = Sunday, 7 = Saturday
            if weekday != 1 && weekday != 7 {
                remaining -= 1
            }
        }

        return current
    }
}
