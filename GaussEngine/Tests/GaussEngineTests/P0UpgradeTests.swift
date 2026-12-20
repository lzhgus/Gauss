import XCTest
@testable import GaussEngine

/// Unit tests covering all Phase P0 upgrades in GaussEngine:
/// - P0-1: Formatter cache & thread safety, thousands-comma parsing, CurrencyConverter thread safety
/// - P0-2: Base conversion output, Unicode operators & `x` multiply, implicit multiplication, reverse percentages
/// - P0-3: Document total aggregation, definedVariableNames, variable-prioritized CompletionProvider
final class P0UpgradeTests: XCTestCase {

    var engine: GaussEngine!

    override func setUp() {
        super.setUp()
        engine = try! GaussEngine()
    }

    // MARK: - P0-1.1 Formatter Cache & Thread Safety

    func testFormatterCachePreservesCurrencyAndNumberOutputs() {
        var formatter = ValueFormatter(definitions: engine.definitions)

        formatter.maxDecimalPlaces = 2
        XCTAssertEqual(formatter.format(.number(1234567)), "1,234,567")
        XCTAssertEqual(formatter.format(.number(1234.5)), "1,234.5")
        XCTAssertEqual(formatter.format(.currency(7.3, "USD")), "$7.30")
        XCTAssertEqual(formatter.format(.currency(7.001, "USD")), "$7")
        XCTAssertEqual(formatter.format(.currency(1000, "USD")), "$1,000")

        formatter.maxDecimalPlaces = 4
        XCTAssertEqual(formatter.format(.currency(0.0067, "USD")), "$0.0067")
        XCTAssertEqual(formatter.format(.currency(7.3, "USD")), "$7.30")

        formatter.maxDecimalPlaces = 0
        XCTAssertEqual(formatter.format(.currency(7.6, "USD")), "$8")

        let date = Date(timeIntervalSince1970: 1_704_067_200) // 2024-01-01 UTC
        formatter.dateFormatString = "yyyy-MM-dd"
        let firstDate = formatter.format(.date(date))
        let secondDate = formatter.format(.date(date))
        XCTAssertEqual(firstDate, secondDate)
        XCTAssertFalse(firstDate.isEmpty)
    }

    func testFormatterThreadSafetyUnderConcurrency() {
        let definitions = engine.definitions
        let date = Date(timeIntervalSince1970: 1_704_067_200)
        let lock = NSLock()
        var mismatches: [String] = []

        DispatchQueue.concurrentPerform(iterations: 200) { idx in
            var formatter = ValueFormatter(definitions: definitions)
            let precision = idx % 5
            formatter.maxDecimalPlaces = precision
            formatter.dateFormatString = (idx % 2 == 0) ? "yyyy-MM-dd" : "MMM d, yyyy"

            let numStr = formatter.format(.number(1234567.0))
            if numStr != "1,234,567" {
                lock.lock()
                mismatches.append("number: \(numStr)")
                lock.unlock()
            }

            let curStr = formatter.format(.currency(1234.5, "USD"))
            let expectedCur = precision == 0 ? "$1,234" : (precision == 1 ? "$1,234.5" : "$1,234.50")
            if curStr != expectedCur {
                lock.lock()
                mismatches.append("currency(p=\(precision)): got \(curStr), expected \(expectedCur)")
                lock.unlock()
            }

            let dateStr = formatter.format(.date(date))
            if dateStr.isEmpty {
                lock.lock()
                mismatches.append("empty date")
                lock.unlock()
            }
        }

        XCTAssertTrue(mismatches.isEmpty, "Concurrent formatting mismatches: \(mismatches.prefix(5))")
    }

    // MARK: - P0-1.2 Thousands-Comma Parsing

    func testThousandsCommaNumbers() {
        XCTAssertEqual(engine.evaluateLine("1,234").value, .number(1234))
        XCTAssertEqual(engine.evaluateLine("1,234.56").value, .number(1234.56))
        XCTAssertEqual(engine.evaluateLine("1,000,000").value, .number(1_000_000))
        XCTAssertEqual(engine.evaluateLine("12,345 + 67,890").value, .number(80_235))
        XCTAssertEqual(engine.evaluateLine("$1,234.50").value, .currency(1234.5, "USD"))
        XCTAssertEqual(engine.evaluateLine("$1,234.50 + $2,000").value, .currency(3234.5, "USD"))
    }

    func testThousandsCommaDoesNotBreakRgbOrFunctionArguments() {
        let tokenizer = Tokenizer(definitions: engine.definitions)

        XCTAssertEqual(tokenizer.tokenize("rgb(255, 87, 51)"), [.rgbColor(255, 87, 51)])
        XCTAssertEqual(tokenizer.tokenize("rgb(255,87,51)"), [.rgbColor(255, 87, 51)])
        XCTAssertEqual(tokenizer.tokenize("rgb(255,100,200)"), [.rgbColor(255, 100, 200)])

        XCTAssertEqual(
            tokenizer.tokenize("pow(2, 3)"),
            [.identifier("pow"), .leftParen, .number(2), .comma, .number(3), .rightParen]
        )
        XCTAssertEqual(
            tokenizer.tokenize("root(2,16)"),
            [.identifier("root"), .leftParen, .number(2), .comma, .number(16), .rightParen]
        )
        XCTAssertEqual(engine.evaluateLine("root(2, 16)").value, .number(4))
        XCTAssertEqual(engine.evaluateLine("root(2,16)").value, .number(4))

        // Invalid thousands groupings must not be merged
        XCTAssertEqual(tokenizer.tokenize("1,23"), [.number(1), .comma, .number(23)])
        XCTAssertEqual(tokenizer.tokenize("1,2345"), [.number(1), .comma, .number(2345)])
        XCTAssertEqual(tokenizer.tokenize("1234,567"), [.number(1234), .comma, .number(567)])
    }

    // MARK: - P0-1.3 CurrencyConverter Thread Safety

    func testCurrencyConverterThreadSafety() {
        let converter = CurrencyConverter()
        let lock = NSLock()
        var unexpectedNil = 0

        DispatchQueue.concurrentPerform(iterations: 200) { idx in
            if idx % 3 == 0 {
                converter.updateRates(["USD": 1.0, "EUR": 0.90 + Double(idx % 5) * 0.01])
            } else if idx % 3 == 1 {
                if converter.convert(100, from: "USD", to: "EUR") == nil {
                    lock.lock()
                    unexpectedNil += 1
                    lock.unlock()
                }
            } else {
                _ = converter.rates["USD"]
            }
        }

        XCTAssertEqual(unexpectedNil, 0)
        XCTAssertNotNil(converter.convert(100, from: "USD", to: "EUR"))
    }

    // MARK: - P0-2.1 Base Conversion Output

    func testBaseConversionOutputs() {
        XCTAssertEqual(engine.evaluateLine("255 in hex").value, .string("0xFF"))
        XCTAssertEqual(engine.evaluateLine("255 in hex").formatted, "0xFF")
        XCTAssertEqual(engine.evaluateLine("255 in hexadecimal").value, .string("0xFF"))
        XCTAssertEqual(engine.evaluateLine("-255 in hex").value, .string("-0xFF"))
        XCTAssertEqual(engine.evaluateLine("0 in hex").value, .string("0x0"))

        XCTAssertEqual(engine.evaluateLine("10 in bin").value, .string("0b1010"))
        XCTAssertEqual(engine.evaluateLine("10 in binary").value, .string("0b1010"))
        XCTAssertEqual(engine.evaluateLine("-10 in bin").value, .string("-0b1010"))
        XCTAssertEqual(engine.evaluateLine("0 in bin").value, .string("0b0"))

        XCTAssertEqual(engine.evaluateLine("63 in oct").value, .string("0o77"))
        XCTAssertEqual(engine.evaluateLine("63 in octal").value, .string("0o77"))
        XCTAssertEqual(engine.evaluateLine("-63 in oct").value, .string("-0o77"))

        XCTAssertEqual(engine.evaluateLine("0xFF in dec").value, .number(255))
        XCTAssertEqual(engine.evaluateLine("0b1010 in decimal").value, .number(10))
        XCTAssertEqual(engine.evaluateLine("0o77 to hex").value, .string("0x3F"))
        XCTAssertEqual(engine.evaluateLine("0xFF in bin").value, .string("0b11111111"))
    }

    func testBaseConversionOutOfRangeAndNonFiniteReturnUndefined() {
        XCTAssertEqual(engine.evaluateLine("(2 ^ 100) in hex").value, .undefined)
        XCTAssertEqual(engine.evaluateLine("(2 ^ 100) in bin").value, .undefined)
        XCTAssertEqual(engine.evaluateLine("(2 ^ 100) in oct").value, .undefined)
        XCTAssertEqual(engine.evaluateLine("(1 / 0) in hex").value, .undefined)
    }

    // MARK: - P0-2.2 Unicode Operators, `x` Multiplication, and Implicit Multiplication

    func testUnicodeOperators() {
        XCTAssertEqual(engine.evaluateLine("6 × 7").value, .number(42))
        XCTAssertEqual(engine.evaluateLine("20 ÷ 4").value, .number(5))
        XCTAssertEqual(engine.evaluateLine("10 − 3").value, .number(7))
        XCTAssertEqual(engine.evaluateLine("(10 − 2) × 3 ÷ 4").value, .number(6))
    }

    func testXMultiplicationPreservesHexAndVariableX() {
        XCTAssertEqual(engine.evaluateLine("5x4").value, .number(20))
        XCTAssertEqual(engine.evaluateLine("10x20").value, .number(200))
        XCTAssertEqual(engine.evaluateLine("5X4").value, .number(20))
        XCTAssertEqual(engine.evaluateLine("5x4x3").value, .number(60))
        XCTAssertEqual(engine.evaluateLine("2.5x4").value, .number(10))
        XCTAssertEqual(engine.evaluateLine("$5x4").value, .currency(20, "USD"))
        XCTAssertEqual(engine.evaluateLine("5 x 4").value, .number(20))
        XCTAssertEqual(engine.evaluateLine("(2 + 3) x 4").value, .number(20))

        // Hex literals remain untouched
        XCTAssertEqual(engine.evaluateLine("0xFF").value, .number(255))
        XCTAssertEqual(engine.evaluateLine("0X10").value, .number(16))

        // Variable named x remains untouched
        let varResults = engine.evaluateDocument("x = 5\nx + 1\n10 + x")
        XCTAssertEqual(varResults[0].value, .number(5))
        XCTAssertEqual(varResults[1].value, .number(6))
        XCTAssertEqual(varResults[2].value, .number(15))
    }

    func testImplicitMultiplication() {
        XCTAssertEqual(engine.evaluateLine("2(3+4)").value, .number(14))
        XCTAssertEqual(engine.evaluateLine("(2)(3)").value, .number(6))
        XCTAssertEqual(engine.evaluateLine("(1+2)3").value, .number(9))
        XCTAssertEqual(engine.evaluateLine("1 + 2(3+4)").value, .number(15))
        XCTAssertEqual(engine.evaluateLine("2(3)^2").value, .number(18))
        XCTAssertEqual(engine.evaluateLine("-2(3+4)").value, .number(-14))
        XCTAssertEqual(engine.evaluateLine("2sqrt(4)").value, .number(4))
        XCTAssertEqual(engine.evaluateLine("(1+2)sqrt(9)").value, .number(9))

        if case .number(let v) = engine.evaluateLine("2pi").value {
            XCTAssertEqual(v, 2 * Double.pi, accuracy: 0.0001)
        } else {
            XCTFail("Expected numeric result for 2pi")
        }

        if case .number(let v) = engine.evaluateLine("2e").value {
            XCTAssertEqual(v, 2 * M_E, accuracy: 0.0001)
        } else {
            XCTFail("Expected numeric result for 2e")
        }

        // User-defined variable still overrides constant
        let overrideResults = engine.evaluateDocument("e = 10\ne * 2")
        XCTAssertEqual(overrideResults[1].value, .number(20))

        // Units, currencies, and standalone function calls are not disrupted
        XCTAssertEqual(engine.evaluateLine("2m").value, .unit(2, "meter", "length"))
        XCTAssertEqual(engine.evaluateLine("2usd").value, .currency(2, "USD"))
        XCTAssertEqual(engine.evaluateLine("sin(0)").value, .number(0))
    }

    // MARK: - P0-2.3 Complete Reverse Percentage & Percentage Comparison

    func testPercentOnWhatIs() {
        if case .number(let v) = engine.evaluateLine("20% on what is 120").value {
            XCTAssertEqual(v, 100, accuracy: 0.0001)
        } else {
            XCTFail("Expected number 100")
        }

        if case .currency(let amount, let code) = engine.evaluateLine("15% on what is $115").value {
            XCTAssertEqual(code, "USD")
            XCTAssertEqual(amount, 100, accuracy: 0.0001)
        } else {
            XCTFail("Expected USD currency 100")
        }

        if case .unit(let amount, let id, _) = engine.evaluateLine("25% on what is 50 cm").value {
            XCTAssertEqual(id, "centimeter")
            XCTAssertEqual(amount, 40, accuracy: 0.0001)
        } else {
            XCTFail("Expected unit 40 cm")
        }
    }

    func testPercentOffWhatIs() {
        if case .number(let v) = engine.evaluateLine("20% off what is 80").value {
            XCTAssertEqual(v, 100, accuracy: 0.0001)
        } else {
            XCTFail("Expected number 100")
        }

        if case .currency(let amount, let code) = engine.evaluateLine("15% off what is $85").value {
            XCTAssertEqual(code, "USD")
            XCTAssertEqual(amount, 100, accuracy: 0.0001)
        } else {
            XCTFail("Expected USD currency 100")
        }

        XCTAssertEqual(engine.evaluateLine("100% off what is 0").value, .undefined)
    }

    func testAsPercentOfOnOff() {
        XCTAssertEqual(engine.evaluateLine("75 as a % of 600").value, .percentage(12.5))
        XCTAssertEqual(engine.evaluateLine("75 as % of 600").value, .percentage(12.5))

        let onResult = engine.evaluateLine("120 as a % on 100")
        XCTAssertEqual(onResult.value, .percentage(20))
        XCTAssertEqual(onResult.formatted, "20 %")
        XCTAssertEqual(engine.evaluateLine("120 as % on 100").value, .percentage(20))

        let offResult = engine.evaluateLine("80 as a % off 100")
        XCTAssertEqual(offResult.value, .percentage(20))
        XCTAssertEqual(offResult.formatted, "20 %")
        XCTAssertEqual(engine.evaluateLine("80 as % off 100").value, .percentage(20))

        // Currencies and units
        XCTAssertEqual(engine.evaluateLine("$120 as a % on $100").value, .percentage(20))
        XCTAssertEqual(engine.evaluateLine("50 cm as a % of 1 m").value, .percentage(50))

        // Zero denominator -> undefined
        XCTAssertEqual(engine.evaluateLine("120 as a % on 0").value, .undefined)
        XCTAssertEqual(engine.evaluateLine("80 as a % off 0").value, .undefined)
    }

    // MARK: - P0-3 Document Total, Defined Variables & Variable Completion

    func testDocumentTotal() {
        _ = engine.evaluateDocument("# Title\n// comment")
        XCTAssertEqual(engine.documentTotal(), .undefined)

        _ = engine.evaluateDocument("10\n20\n30")
        XCTAssertEqual(engine.documentTotal(), .number(60))

        engine.currencyConverter.updateRates(["USD": 1.0, "EUR": 0.5])
        _ = engine.evaluateDocument("10 usd\n10 eur")
        XCTAssertEqual(engine.documentTotal(), .currency(30, "USD"))

        _ = engine.evaluateDocument("1 km\n500 m")
        XCTAssertEqual(engine.documentTotal(), .unit(1.5, "kilometer", "length"))
    }

    func testDefinedVariableNamesAndCompletionPriority() {
        _ = engine.evaluateDocument("myTax = 8%\nmyBudget = $500\nmeters = 10")
        XCTAssertEqual(engine.definedVariableNames, ["meters", "myBudget", "myTax"])

        let suggestions = engine.completionProvider.completions(
            for: "my",
            variables: engine.definedVariableNames,
            limit: 5
        )
        XCTAssertEqual(Array(suggestions.prefix(2)), ["myBudget", "myTax"])

        // Case-insensitive match and deduplication against built-ins ("meters" is also a unit variant)
        let deduped = engine.completionProvider.completions(
            for: "met",
            variables: ["Meters", "meters"],
            limit: 10
        )
        XCTAssertEqual(deduped.first, "Meters")
        let lowerMatches = deduped.filter { $0.lowercased() == "meters" }
        XCTAssertEqual(lowerMatches.count, 1)

        // Exact match is excluded
        let exact = engine.completionProvider.completions(
            for: "myTax",
            variables: ["myTax"],
            limit: 5
        )
        XCTAssertFalse(exact.contains("myTax"))

        // Backwards-compatible call without variables parameter
        let legacy = engine.completionProvider.completions(for: "met", limit: 3)
        XCTAssertFalse(legacy.isEmpty)
    }
}
