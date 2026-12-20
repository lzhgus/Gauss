import XCTest
@testable import GaussEngine

/// Verification suite for Phase P2 upgrades:
/// - P2-1: Decimal precision arithmetic & thread-safe evaluateSnapshot
/// - P2-3: Chinese natural language operators/keywords/timezones & inline user-defined functions
final class P2UpgradeTests: XCTestCase {

    var engine: GaussEngine!

    override func setUp() {
        super.setUp()
        engine = try! GaussEngine()
    }

    // MARK: - P2-1: Decimal Precision Arithmetic

    func testDecimalArithmeticEliminatesFloatingPointDrift() {
        let r1 = engine.evaluateLine("0.1 + 0.2")
        XCTAssertEqual(r1.value, .number(0.3))
        XCTAssertEqual(r1.formatted, "0.3")
        XCTAssertEqual(r1.parsableString, "0.3")

        let r2 = engine.evaluateLine("1.1 + 2.2")
        XCTAssertEqual(r2.value, .number(3.3))
        XCTAssertEqual(r2.formatted, "3.3")
        XCTAssertEqual(r2.parsableString, "3.3")

        let r3 = engine.evaluateLine("$0.1 + $0.2")
        XCTAssertEqual(r3.value, .currency(0.3, "USD"))
        XCTAssertEqual(r3.formatted, "$0.30")
        XCTAssertEqual(r3.parsableString, "0.3 USD")

        let r4 = engine.evaluateLine("19.99 * 100")
        XCTAssertEqual(r4.value, .number(1999))
        XCTAssertEqual(r4.formatted, "1,999")
        XCTAssertEqual(r4.parsableString, "1999")

        let r5 = engine.evaluateLine("0.3 - 0.1")
        XCTAssertEqual(r5.value, .number(0.2))
        XCTAssertEqual(r5.parsableString, "0.2")
    }

    func testDecimalPercentageArithmeticHasNoGlitches() {
        let r1 = engine.evaluateLine("10% of 0.3")
        XCTAssertEqual(r1.value, .number(0.03))
        XCTAssertEqual(r1.formatted, "0.03")
        XCTAssertEqual(r1.parsableString, "0.03")

        let r2 = engine.evaluateLine("10% of 0.7")
        XCTAssertEqual(r2.value, .number(0.07))
        XCTAssertEqual(r2.parsableString, "0.07")

        let r3 = engine.evaluateLine("20% on 0.1")
        XCTAssertEqual(r3.value, .number(0.12))
        XCTAssertEqual(r3.parsableString, "0.12")

        let r4 = engine.evaluateLine("0.3 * 10%")
        XCTAssertEqual(r4.value, .number(0.03))
        XCTAssertEqual(r4.parsableString, "0.03")

        let r5 = engine.evaluateLine("0.1 + 20%")
        XCTAssertEqual(r5.value, .number(0.12))
        XCTAssertEqual(r5.parsableString, "0.12")
    }

    func testDecimalSumAggregationAndLargeDoubleFallback() {
        let doc = "0.1\n0.2\nsum"
        let results = engine.evaluateDocument(doc)
        XCTAssertEqual(results[2].value, .number(0.3))
        XCTAssertEqual(results[2].parsableString, "0.3")

        // Exceeding Decimal range falls back safely to Double without crashing
        let huge = engine.evaluateLine("10^200 * 10^200")
        XCTAssertEqual(huge.value, .infinity(false))
    }

    // MARK: - P2-1: evaluateSnapshot Concurrency & Large Documents

    func testEvaluateSnapshotConcurrencyAndContextIsolation() {
        // Seed stateful context with a known variable
        _ = engine.evaluateDocument("sentinel = 999")
        XCTAssertEqual(engine.context.getVariable("sentinel"), .number(999))

        let lock = NSLock()
        var failures: [String] = []

        DispatchQueue.concurrentPerform(iterations: 80) { idx in
            let doc = """
            base = \(idx + 1)
            bonus(x) = x * 2
            bonus(base) + 0.1 + 0.2
            """
            let snapshot = engine.evaluateSnapshot(doc)
            let expected = Double((idx + 1) * 2) + 0.3
            if snapshot.results.count != 3 {
                lock.lock()
                failures.append("Unexpected line count at \(idx)")
                lock.unlock()
                return
            }
            if case .number(let v) = snapshot.results[2].value {
                if abs(v - expected) > 1e-9 {
                    lock.lock()
                    failures.append("Mismatch at \(idx): got \(v), expected \(expected)")
                    lock.unlock()
                }
            } else {
                lock.lock()
                failures.append("Non-numeric result at \(idx): \(snapshot.results[2].value)")
                lock.unlock()
            }
            if snapshot.definedVariableNames != ["base"] || snapshot.definedFunctionNames != ["bonus"] {
                lock.lock()
                failures.append("Metadata mismatch at \(idx)")
                lock.unlock()
            }
        }

        XCTAssertTrue(failures.isEmpty, "Snapshot concurrency errors: \(failures.prefix(5))")
        // Stateful main context must remain untouched by snapshot evaluations
        XCTAssertEqual(engine.context.getVariable("sentinel"), .number(999))
        XCTAssertNil(engine.context.getVariable("base"))
    }

    func testEvaluateSnapshotLargeDocument() {
        let lines = (1...150).map { "\($0)" } + ["sum"]
        let doc = lines.joined(separator: "\n")
        let snapshot = engine.evaluateSnapshot(doc)

        XCTAssertEqual(snapshot.results.count, 151)
        // Sum of 1...150 = 11325
        XCTAssertEqual(snapshot.results[150].value, .number(11325))
        XCTAssertEqual(snapshot.total, .number(11325))
        XCTAssertEqual(snapshot.formattedTotal, "11,325")
    }

    // MARK: - P2-3: Chinese Natural Language & Timezone Aliases

    func testChineseArithmeticOperators() {
        XCTAssertEqual(engine.evaluateLine("10 加 20 乘 3").value, .number(70))
        XCTAssertEqual(engine.evaluateLine("100 减 30 除以 5").value, .number(94))
        XCTAssertEqual(engine.evaluateLine("6 乘以 7").value, .number(42))
        XCTAssertEqual(engine.evaluateLine("81 除 9").value, .number(9))
        // Compact unspaced CJK operators next to digits
        XCTAssertEqual(engine.evaluateLine("10加20乘以3").value, .number(70))
    }

    func testChinesePercentageAndCurrencyConversion() {
        engine.currencyConverter.updateRates(["USD": 1.0, "CNY": 7.2])

        XCTAssertEqual(engine.evaluateLine("20% 的 150").value, .number(30))
        XCTAssertEqual(engine.evaluateLine("20%的150").value, .number(30))

        let spaced = engine.evaluateLine("100 美元 换成 人民币")
        XCTAssertEqual(spaced.value, .currency(720, "CNY"))
        XCTAssertEqual(spaced.formatted, "¥720")

        let tightNum = engine.evaluateLine("100美元 换成 人民币")
        XCTAssertEqual(tightNum.value, .currency(720, "CNY"))

        let fullyCompact = engine.evaluateLine("100美元换成人民币")
        XCTAssertEqual(fullyCompact.value, .currency(720, "CNY"))

        let equalHowMuch = engine.evaluateLine("100美元等于多少人民币")
        XCTAssertEqual(equalHowMuch.value, .currency(720, "CNY"))

        let converted = engine.evaluateLine("100 美元 转成 人民币")
        XCTAssertEqual(converted.value, .currency(720, "CNY"))
    }

    func testChineseTimezoneAliasesAndNowConversion() {
        let nowTokyo = engine.evaluateLine("现在 换成 东京")
        if case .string(let s) = nowTokyo.value {
            XCTAssertTrue(s.contains("JST"), "Expected JST in '\(s)'")
        } else {
            XCTFail("Expected formatted time string for '现在 换成 东京', got \(nowTokyo.value)")
        }

        let compactTokyo = engine.evaluateLine("现在换成东京")
        if case .string(let s) = compactTokyo.value {
            XCTAssertTrue(s.contains("JST"), "Expected JST in '\(s)'")
        } else {
            XCTFail("Expected formatted time string for '现在换成东京', got \(compactTokyo.value)")
        }

        let requiredCities = [
            "北京", "上海", "香港", "台北", "东京", "首尔", "新加坡", "悉尼",
            "伦敦", "巴黎", "柏林", "莫斯科", "迪拜", "纽约", "洛杉矶",
            "旧金山", "芝加哥", "西雅图", "多伦多", "本地"
        ]
        for city in requiredCities {
            XCTAssertNotNil(TimeZoneConverter.resolve(city), "Chinese city alias '\(city)' must resolve")
        }

        XCTAssertTrue(TimeZoneConverter.containsLiveTimeExpression("现在 换成 东京"))
    }

    func testChineseSpecialTokensAndSpannedRanges() {
        let doc = """
        # 第一组
        10
        20
        总和
        平均
        # 第二组
        30
        上一行 加 10
        合计
        总计
        """
        let results = engine.evaluateDocument(doc)
        XCTAssertEqual(results[3].value, .number(30))   // 总和
        XCTAssertEqual(results[4].value, .number(15))   // 平均
        XCTAssertEqual(results[7].value, .number(40))   // 上一行 加 10
        XCTAssertEqual(results[8].value, .number(70))   // 合计 (30 + 40)
        XCTAssertEqual(results[9].value, .number(100))  // 总计 (10 + 20 + 30 + 40)

        // Date keywords
        if case .date = engine.evaluateLine("今天").value {} else { XCTFail("今天 should produce date") }
        if case .date = engine.evaluateLine("明天").value {} else { XCTFail("明天 should produce date") }
        if case .date = engine.evaluateLine("昨天").value {} else { XCTFail("昨天 should produce date") }
        if case .date = engine.evaluateLine("现在").value {} else { XCTFail("现在 should produce date") }

        // Exact UTF-16 SpannedToken ranges on CJK input
        let line = "100美元 换成 人民币"
        let nsLine = line as NSString
        let res = engine.evaluateLine(line)
        for spanned in res.spannedTokens {
            XCTAssertLessThanOrEqual(NSMaxRange(spanned.range), nsLine.length)
        }
        let currencySpans = res.spannedTokens.filter { $0.kind == .currency }
        XCTAssertEqual(currencySpans.map { nsLine.substring(with: $0.range) }, ["美元", "人民币"])
        let kwSpans = res.spannedTokens.filter { $0.kind == .keyword }
        XCTAssertEqual(kwSpans.map { nsLine.substring(with: $0.range) }, ["换成"])
    }

    // MARK: - P2-3: Inline Custom Functions

    func testInlineCustomFunctionsSingleAndMultiParam() {
        let doc = """
        tax(x) = x * 1.08
        tax(200)
        tax($100)
        bmi(w, h) = w / h^2
        bmi(70, 1.75)
        discount(p, d) = d off p
        discount($200, 15%)
        """
        let results = engine.evaluateDocument(doc)

        // Definition lines return .undefined and stay empty in result pane
        XCTAssertEqual(results[0].value, .undefined)
        XCTAssertEqual(results[0].formatted, "")
        XCTAssertEqual(results[3].value, .undefined)
        XCTAssertEqual(results[5].value, .undefined)

        // Single-arg numeric & currency calls
        XCTAssertEqual(results[1].value, .number(216))
        XCTAssertEqual(results[1].formatted, "216")
        XCTAssertEqual(results[2].value, .currency(108, "USD"))
        XCTAssertEqual(results[2].formatted, "$108")

        // Multi-arg numeric call: 70 / (1.75^2) = 22.857142... -> "22.86"
        XCTAssertEqual(results[4].formatted, "22.86")

        // Multi-arg currency + percentage call: 15% off $200 = $170
        XCTAssertEqual(results[6].value, .currency(170, "USD"))
        XCTAssertEqual(results[6].formatted, "$170")
    }

    func testInlineCustomFunctionScopeIsolationAndNoTotalPollution() {
        let doc = """
        x = 50
        tax(x) = x * 1.08
        tax(200)
        x
        sum
        """
        let results = engine.evaluateDocument(doc)

        XCTAssertEqual(results[0].value, .number(50))
        XCTAssertEqual(results[1].value, .undefined)
        XCTAssertEqual(results[2].value, .number(216))
        // Outer `x` must not be polluted by parameter `x = 200`
        XCTAssertEqual(results[3].value, .number(50))
        // Sum = 50 + 216 + 50 = 316 (function definition line not counted)
        XCTAssertEqual(results[4].value, .number(316))
        XCTAssertEqual(engine.documentTotal(), .number(316))
    }

    func testInlineCustomFunctionRecursionLimitReturnsCircular() {
        let selfRecursiveDoc = """
        loop(n) = loop(n - 1) + 1
        loop(5)
        """
        let selfResults = engine.evaluateDocument(selfRecursiveDoc)
        XCTAssertEqual(selfResults[1].value, .circular)
        XCTAssertEqual(selfResults[1].formatted, "circular")

        let mutualRecursiveDoc = """
        ping(n) = pong(n)
        pong(n) = ping(n)
        ping(1)
        """
        let mutualResults = engine.evaluateDocument(mutualRecursiveDoc)
        XCTAssertEqual(mutualResults[2].value, .circular)
        XCTAssertEqual(mutualResults[2].formatted, "circular")
    }

    func testInlineCustomFunctionHighlightingAndCompletion() {
        let doc = """
        tax(x) = x * 1.08
        tax(100)
        """
        let results = engine.evaluateDocument(doc)

        // Definition line: `tax` is .function, `x` and `=` are .assignment
        let defSpans = results[0].spannedTokens
        XCTAssertEqual(defSpans.first?.kind, .function)
        XCTAssertTrue(defSpans.contains { $0.kind == .assignment })

        // Call site: `tax` is .function
        let callSpans = results[1].spannedTokens
        XCTAssertEqual(callSpans.first?.kind, .function)

        // CompletionProvider includes defined functions
        XCTAssertEqual(engine.definedFunctionNames, ["tax"])
        let suggestions = engine.completionProvider.completions(
            for: "ta",
            variables: engine.definedVariableNames,
            functions: engine.definedFunctionNames,
            limit: 5
        )
        XCTAssertEqual(suggestions.first, "tax")
    }

    // MARK: - PR #20 Must-Fix Regression Tests

    func testMultiArgCommaTokenizationAndComplexArguments() {
        let tokenizer = Tokenizer(definitions: engine.definitions)
        let input = "add(1, -2)"
        let spanned = tokenizer.tokenizeWithSpans(input)
        let nsInput = input as NSString
        guard let commaPair = spanned.first(where: { $0.token == .comma }) else {
            return XCTFail("Expected .comma token in '\(input)'")
        }
        XCTAssertEqual(nsInput.substring(with: commaPair.range), ",")

        let doc = """
        add(a, b) = a + b
        add(1, -2)
        add(2, (3 + 4))
        add((1 + 1), 3)
        add(2, pi)
        add(2, sqrt(4))
        root(2, (16))
        """
        let results = engine.evaluateDocument(doc)

        XCTAssertEqual(results[0].value, .undefined)
        XCTAssertTrue(results[0].spannedTokens.contains { $0.token == .comma && $0.kind == .operator })
        XCTAssertEqual(results[1].value, .number(-1))
        XCTAssertEqual(results[2].value, .number(9))
        XCTAssertEqual(results[3].value, .number(5))
        if case .number(let v) = results[4].value {
            XCTAssertEqual(v, 2.0 + .pi, accuracy: 1e-9)
        } else {
            XCTFail("Expected number for add(2, pi), got \(results[4].value)")
        }
        XCTAssertEqual(results[5].value, .number(4))
        XCTAssertEqual(results[6].value, .number(4))

        // Date literals with commas remain intact
        let dec = engine.evaluateLine("Dec 25, 2026")
        if case .date(let d) = dec.value {
            let comps = Calendar.current.dateComponents([.year, .month, .day], from: d)
            XCTAssertEqual(comps.year, 2026)
            XCTAssertEqual(comps.month, 12)
            XCTAssertEqual(comps.day, 25)
        } else {
            XCTFail("Expected date for 'Dec 25, 2026', got \(dec.value)")
        }

        let mar = engine.evaluateLine("March 14, 2026")
        if case .date(let d) = mar.value {
            let comps = Calendar.current.dateComponents([.year, .month, .day], from: d)
            XCTAssertEqual(comps.year, 2026)
            XCTAssertEqual(comps.month, 3)
            XCTAssertEqual(comps.day, 14)
        } else {
            XCTFail("Expected date for 'March 14, 2026', got \(mar.value)")
        }
    }

    func testBranchingRecursionDoSShortCircuitsWithinBudget() {
        let branchingDoc = """
        f(x) = f(x) + f(x) + f(x)
        f(1)
        g(x) = x * 2
        g(21)
        """
        let start = CFAbsoluteTimeGetCurrent()
        let results = engine.evaluateDocument(branchingDoc)
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        XCTAssertEqual(results[1].value, .circular)
        XCTAssertEqual(results[1].formatted, "circular")
        XCTAssertLessThan(elapsed, 0.5, "Branching recursion must short-circuit in milliseconds")

        // Per-line call budget resets for subsequent lines
        XCTAssertEqual(results[3].value, .number(42))

        // Nested argument recursion also short-circuits cleanly
        let nestedDoc = """
        h(x) = h(h(x)) + h(x)
        h(1)
        """
        let nestedStart = CFAbsoluteTimeGetCurrent()
        let nestedResults = engine.evaluateDocument(nestedDoc)
        let nestedElapsed = CFAbsoluteTimeGetCurrent() - nestedStart
        XCTAssertEqual(nestedResults[1].value, .circular)
        XCTAssertLessThan(nestedElapsed, 0.5)
    }

    func testCubicInchUnitVariantAndInKeywordSafety() {
        let cuIn = engine.evaluateLine("1 cu in to cm3")
        if case .unit(let val, let id, _) = cuIn.value {
            XCTAssertEqual(id, "cubic_centimeter")
            XCTAssertEqual(val, 16.387064, accuracy: 0.001)
        } else {
            XCTFail("Expected cubic_centimeter unit for '1 cu in to cm3', got \(cuIn.value)")
        }
        XCTAssertEqual(cuIn.formatted, "16.39 cm³")

        // Ensure 'in' conversion keyword after non-compound units is unaffected
        let meters = engine.evaluateLine("5 m in cm")
        XCTAssertEqual(meters.value, .unit(500, "centimeter", "length"))
        XCTAssertEqual(meters.formatted, "500 cm")

        // Standalone inch conversion remains intact
        let inch = engine.evaluateLine("1 in to cm")
        XCTAssertEqual(inch.formatted, "2.54 cm")
    }

    func testNaNUndefinedAndNegativeZeroNormalization() {
        // Domain errors producing NaN must become .undefined with empty formatted & parsableString
        for expr in ["sqrt(-1)", "log(-5)", "ln(-1)", "asin(2)", "acos(2)", "fact(-1)", "5 % 0"] {
            let res = engine.evaluateLine(expr)
            XCTAssertEqual(res.value, .undefined, "Expected .undefined for '\(expr)', got \(res.value)")
            XCTAssertEqual(res.formatted, "", "Expected empty formatted for '\(expr)'")
            XCTAssertEqual(res.parsableString, "", "Expected empty parsableString for '\(expr)'")
        }

        // ValueFormatter directly given .number(.nan) must never output "∞"
        let formatter = ValueFormatter(definitions: engine.definitions)
        XCTAssertEqual(formatter.format(.number(.nan)), "")
        XCTAssertEqual(formatter.formatParsable(.number(.nan)), "")
        XCTAssertEqual(formatter.format(.currency(.nan, "USD")), "")

        // Negative zero & rounded negative zero normalization
        let negZero = engine.evaluateLine("-0")
        XCTAssertEqual(negZero.value, .number(0.0))
        XCTAssertEqual(negZero.formatted, "0")
        XCTAssertEqual(negZero.parsableString, "0")

        let tinyNeg = engine.evaluateLine("-0.0001")
        XCTAssertEqual(tinyNeg.formatted, "0")

        let negZeroDollar = engine.evaluateLine("-$0")
        XCTAssertEqual(negZeroDollar.formatted, "$0")

        let tinyNegDollar = engine.evaluateLine("-$0.0001")
        XCTAssertEqual(tinyNegDollar.formatted, "$0")

        // Non-zero negative currency preserves negative sign
        let negHalfDollar = engine.evaluateLine("-$0.50")
        XCTAssertEqual(negHalfDollar.formatted, "$-0.50")
    }

    func testLargeFactorialAndOutOfRangeIntegerOpsDoNotHangOrTrap() {
        let start = CFAbsoluteTimeGetCurrent()
        let hugeFact = engine.evaluateLine("fact(1000000000)")
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertEqual(hugeFact.value, .infinity(false))
        XCTAssertEqual(hugeFact.formatted, "∞")
        XCTAssertLessThan(elapsed, 0.2)

        let overflowFact = engine.evaluateLine("fact(10^30)")
        XCTAssertEqual(overflowFact.value, .infinity(false))

        let overflowBitwise = engine.evaluateLine("(10^30) band 1")
        XCTAssertEqual(overflowBitwise.value, .undefined)

        let overflowRandom = engine.evaluateLine("random between 1 and 10^30")
        XCTAssertEqual(overflowRandom.value, .undefined)
    }
}
