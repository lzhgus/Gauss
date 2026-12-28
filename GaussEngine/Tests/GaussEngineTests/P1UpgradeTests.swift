import XCTest
@testable import GaussEngine

/// Comprehensive tests for Phase P1 upgrades in GaussEngine:
/// - P1-1: SpannedToken with exact UTF-16 NSRange (ASCII, CJK, Emoji, leading spaces) & semantic kinds
/// - P1-2: Dynamic SI/IEC prefixes from prefixes.json, expanded ~160 fiats + 11 cryptos, CSS units & variable overrides
/// - P1-4: Section-scoped sum/avg & grandtotal, inline quoted comments, harmless NL labels, offline TimeZone, NSDataDetector dates
/// - P1-5: Lossless parsableString for dual-format clipboard
final class P1UpgradeTests: XCTestCase {

    private var engine: GaussEngine!

    override func setUp() {
        super.setUp()
        engine = try! GaussEngine()
    }

    // MARK: - P1-1: SpannedToken & UTF-16 NSRange

    func testSpannedTokensASCIIWithLeadingSpaces() {
        let line = "   tax = $100 * 8%"
        let result = engine.evaluateLine(line)
        let ns = line as NSString

        let pairs = result.spannedTokens.map { (ns.substring(with: $0.range), $0.kind) }
        XCTAssertEqual(pairs.count, 5)
        XCTAssertEqual(pairs[0].0, "tax")
        XCTAssertEqual(pairs[0].1, .assignment)
        XCTAssertEqual(pairs[1].0, "=")
        XCTAssertEqual(pairs[1].1, .operator)
        XCTAssertEqual(pairs[2].0, "$100")
        XCTAssertEqual(pairs[2].1, .currency)
        XCTAssertEqual(pairs[3].0, "*")
        XCTAssertEqual(pairs[3].1, .operator)
        XCTAssertEqual(pairs[4].0, "8%")
        XCTAssertEqual(pairs[4].1, .number)
    }

    func testSpannedTokensWithChineseAndEmojiUTF16Offsets() {
        let line = "  房租: 100 \"🏠 月租\" + 50 \"电费\""
        let result = engine.evaluateLine(line)
        let ns = line as NSString

        XCTAssertEqual(result.value, .number(150))
        XCTAssertEqual(result.lineType, .label("房租"))

        // Verify every span extracts the exact substring via NSString (UTF-16)
        let substrings = result.spannedTokens.map { ns.substring(with: $0.range) }
        XCTAssertEqual(substrings, ["房租:", "100", "\"🏠 月租\"", "+", "50", "\"电费\""])

        let kinds = result.spannedTokens.map(\.kind)
        XCTAssertEqual(kinds, [.label, .number, .comment, .operator, .number, .comment])
    }

    func testSpannedTokensSemanticCategories() {
        let headerRes = engine.evaluateLine("  # 🚀 Q4 Budget")
        let headerNS = "  # 🚀 Q4 Budget" as NSString
        XCTAssertEqual(headerRes.spannedTokens.count, 1)
        XCTAssertEqual(headerRes.spannedTokens[0].kind, .header)
        XCTAssertEqual(headerNS.substring(with: headerRes.spannedTokens[0].range), "# 🚀 Q4 Budget")

        let fnLine = "sqrt(16) + 5 km in m"
        let fnRes = engine.evaluateLine(fnLine)
        let fnNS = fnLine as NSString
        let byText = Dictionary(uniqueKeysWithValues: fnRes.spannedTokens.map { (fnNS.substring(with: $0.range), $0.kind) })
        XCTAssertEqual(byText["sqrt"], .function)
        XCTAssertEqual(byText["("], .parenthesis)
        XCTAssertEqual(byText[")"], .parenthesis)
        XCTAssertEqual(byText["16"], .number)
        XCTAssertEqual(byText["km"], .unit)
        XCTAssertEqual(byText["in"], .keyword)
        XCTAssertEqual(byText["m"], .unit)

        let strLine = "\"hello\" in base64"
        let strRes = engine.evaluateLine(strLine)
        XCTAssertEqual(strRes.spannedTokens[0].kind, .string)
        XCTAssertEqual(strRes.spannedTokens[1].kind, .keyword)
        XCTAssertEqual(strRes.spannedTokens[2].kind, .keyword)

        let colorRes = engine.evaluateLine("#FF5733 in rgb")
        XCTAssertEqual(colorRes.spannedTokens[0].kind, .color)
    }

    // MARK: - P1-2: Dynamic SI/IEC Prefixes

    func testDynamicSIPrefixesLoadedAndConvertible() {
        XCTAssertEqual(engine.definitions.siPrefixes.count, 20)
        XCTAssertEqual(engine.definitions.iecPrefixes.count, 8)

        // Decimeters / hectometers / megameters
        if case .unit(let val, let id, _) = engine.evaluateLine("10 dm in m").value {
            XCTAssertEqual(id, "meter")
            XCTAssertEqual(val, 1.0, accuracy: 1e-6)
        } else {
            XCTFail("Expected 10 dm in m -> 1 m")
        }

        if case .unit(let val, let id, _) = engine.evaluateLine("1 Mm in km").value {
            XCTAssertEqual(id, "kilometer")
            XCTAssertEqual(val, 1000.0, accuracy: 1e-6)
        } else {
            XCTFail("Expected 1 Mm in km -> 1000 km")
        }

        // Micrograms / nanograms
        if case .unit(let val, let id, _) = engine.evaluateLine("1000 ug in mg").value {
            XCTAssertEqual(id, "milligram")
            XCTAssertEqual(val, 1.0, accuracy: 1e-6)
        } else {
            XCTFail("Expected 1000 ug in mg -> 1 mg")
        }

        // Centilitres / decilitres
        if case .unit(let val, let id, _) = engine.evaluateLine("50 cL in L").value {
            XCTAssertEqual(id, "litre")
            XCTAssertEqual(val, 0.5, accuracy: 1e-6)
        } else {
            XCTFail("Expected 50 cL in L -> 0.5 L")
        }

        // Nanoseconds (dynamically derived time unit)
        if case .unit(let val, let id, _) = engine.evaluateLine("1 ms in ns").value {
            XCTAssertEqual(id, "nanosecond")
            XCTAssertEqual(val, 1_000_000.0, accuracy: 1e-3)
        } else {
            XCTFail("Expected 1 ms in ns -> 1000000 ns")
        }
    }

    func testDynamicIEC8LevelPrefixesAndBits() {
        // Pebibyte / Exbibyte / Zebibyte / Yobibyte
        if case .unit(let val, let id, _) = engine.evaluateLine("1 PiB in TiB").value {
            XCTAssertEqual(id, "tebibyte")
            XCTAssertEqual(val, 1024.0, accuracy: 1e-6)
        } else {
            XCTFail("Expected 1 PiB in TiB -> 1024 TiB")
        }

        if case .unit(let val, let id, _) = engine.evaluateLine("1 EiB in PiB").value {
            XCTAssertEqual(id, "pebibyte")
            XCTAssertEqual(val, 1024.0, accuracy: 1e-6)
        } else {
            XCTFail("Expected 1 EiB in PiB -> 1024 PiB")
        }

        if case .unit(let val, let id, _) = engine.evaluateLine("1 YiB in ZiB").value {
            XCTAssertEqual(id, "zebibyte")
            XCTAssertEqual(val, 1024.0, accuracy: 1e-3)
        } else {
            XCTFail("Expected 1 YiB in ZiB -> 1024 ZiB")
        }

        // Prefixed bits
        if case .unit(let val, let id, _) = engine.evaluateLine("8 kbit in KB").value {
            XCTAssertEqual(id, "kilobyte")
            XCTAssertEqual(val, 1.0, accuracy: 1e-6)
        } else {
            XCTFail("Expected 8 kbit in KB -> 1 KB")
        }
    }

    func testAreaAndVolumeSymbolAliases() {
        if case .unit(let val, let id, _) = engine.evaluateLine("1 m² in cm²").value {
            XCTAssertEqual(id, "sq_centimeter")
            XCTAssertEqual(val, 10_000.0, accuracy: 1e-3)
        } else {
            XCTFail("Expected 1 m² in cm² -> 10000 cm²")
        }

        if case .unit(let val, let id, _) = engine.evaluateLine("2 m2 in sq ft").value {
            XCTAssertEqual(id, "sq_foot")
            XCTAssertEqual(val, 2.0 / 0.09290304, accuracy: 1e-3)
        } else {
            XCTFail("Expected 2 m2 in sq ft")
        }

        if case .unit(let val, let id, _) = engine.evaluateLine("1 cu m in L").value {
            XCTAssertEqual(id, "litre")
            XCTAssertEqual(val, 1000.0, accuracy: 1e-3)
        } else {
            XCTFail("Expected 1 cu m in L -> 1000 L")
        }

        if case .unit(let val, let id, _) = engine.evaluateLine("1 m³ in cm³").value {
            XCTAssertEqual(id, "cubic_centimeter")
            XCTAssertEqual(val, 1_000_000.0, accuracy: 1e-1)
        } else {
            XCTFail("Expected 1 m³ in cm³ -> 1000000 cm³")
        }
    }

    // MARK: - P1-2: Expanded Fiats & Cryptocurrencies

    func testExpandedFiatCurrenciesAndCryptos() {
        // ~160 fiats + 11 cryptos
        XCTAssertGreaterThanOrEqual(engine.definitions.currencies.count, 165)

        // Spot-check newly added ISO-4217 fiats
        for code in ["KWD", "QAR", "MAD", "KES", "ISK", "PEN", "RON", "BGN", "KZT", "DOP", "XAF", "XOF"] {
            XCTAssertNotNil(engine.definitions.currencyByCode[code], "Missing fiat currency \(code)")
        }

        // Spot-check all 11 cryptocurrencies
        for crypto in ["BTC", "ETH", "SOL", "USDT", "USDC", "BNB", "XRP", "DOGE", "ADA", "TON", "XNO"] {
            let def = engine.definitions.currencyByCode[crypto]
            XCTAssertNotNil(def, "Missing crypto \(crypto)")
            XCTAssertEqual(def?.symbolPosition, "suffix")
        }

        // Static fallback crypto conversion works offline
        let btcResult = engine.evaluateLine("1 BTC in USD")
        if case .currency(let usd, let code) = btcResult.value {
            XCTAssertEqual(code, "USD")
            XCTAssertGreaterThan(usd, 1000)
        } else {
            XCTFail("Expected 1 BTC in USD to return USD currency, got \(btcResult.value)")
        }

        // Suffix formatting for crypto
        let toBtc = engine.evaluateLine("$48000 in BTC")
        XCTAssertEqual(toBtc.formatted, "1 BTC")

        // Small crypto amounts do not round down to "0 BTC"
        let smallBtc = engine.evaluateLine("$100 in BTC")
        XCTAssertTrue(smallBtc.formatted.hasSuffix(" BTC"))
        XCTAssertNotEqual(smallBtc.formatted, "0 BTC")

        // mergeRates preserves crypto rates when updating fiat rates
        engine.currencyConverter.mergeRates(["KWD": 0.31])
        let kwd = engine.evaluateLine("10 KWD in USD")
        if case .currency(let val, let code) = kwd.value {
            XCTAssertEqual(code, "USD")
            XCTAssertEqual(val, 10.0 / 0.31, accuracy: 0.01)
        } else {
            XCTFail("Expected KWD conversion to work")
        }
        XCTAssertNotNil(engine.currencyConverter.convert(1, from: "ETH", to: "USD"))
    }

    func testNanoXNOCurrency() {
        // Nano (XNO) converts through its static fallback rate, like the other cryptos
        if case .currency(let usd, let code) = engine.evaluateLine("10 XNO in USD").value {
            XCTAssertEqual(code, "USD")
            XCTAssertEqual(usd, 2.1, accuracy: 0.001)
        } else {
            XCTFail("Expected 10 XNO in USD to return USD currency")
        }
        XCTAssertTrue(engine.evaluateLine("$50 in xno").formatted.hasSuffix(" XNO"))

        // "nano" stays the SI prefix, not the coin
        if case .unit(_, let id, _) = engine.evaluateLine("5 nanometers in m").value {
            XCTAssertEqual(id, "meter")
        } else {
            XCTFail("Expected nanometers to stay a length unit")
        }
    }

    // MARK: - P1-2: CSS Units & Variable Overrides

    func testCSSUnitsDefaultBaselines() {
        // 16 px in em = 1 em
        if case .unit(let val, let id, _) = engine.evaluateLine("16 px in em").value {
            XCTAssertEqual(id, "em")
            XCTAssertEqual(val, 1.0, accuracy: 1e-6)
        } else {
            XCTFail("Expected 16 px in em -> 1 em")
        }

        // 1 em in px = 16 px
        if case .unit(let val, let id, _) = engine.evaluateLine("1 em in px").value {
            XCTAssertEqual(id, "pixel")
            XCTAssertEqual(val, 16.0, accuracy: 1e-6)
        } else {
            XCTFail("Expected 1 em in px -> 16 px")
        }

        // 1 in in px = 96 px (both "in" shorthand and "inch")
        if case .unit(let val, let id, _) = engine.evaluateLine("1 in in px").value {
            XCTAssertEqual(id, "pixel")
            XCTAssertEqual(val, 96.0, accuracy: 1e-4)
        } else {
            XCTFail("Expected 1 in in px -> 96 px")
        }

        if case .unit(let val, let id, _) = engine.evaluateLine("1 inch in px").value {
            XCTAssertEqual(id, "pixel")
            XCTAssertEqual(val, 96.0, accuracy: 1e-4)
        } else {
            XCTFail("Expected 1 inch in px -> 96 px")
        }

        // 12 pt in px = 16 px
        if case .unit(let val, let id, _) = engine.evaluateLine("12 pt in px").value {
            XCTAssertEqual(id, "pixel")
            XCTAssertEqual(val, 16.0, accuracy: 1e-3)
        } else {
            XCTFail("Expected 12 pt in px -> 16 px")
        }
    }

    func testCSSUnitsDynamicVariableOverrides() {
        let results = engine.evaluateDocument("""
        em = 14px
        2 em in px
        ppi = 144
        1 inch in px
        rem = 20px
        2 rem in px
        """)

        if case .unit(let val, let id, _) = results[1].value {
            XCTAssertEqual(id, "pixel")
            XCTAssertEqual(val, 28.0, accuracy: 1e-4)
        } else {
            XCTFail("Expected 2 em in px -> 28 px when em = 14px, got \(results[1].value)")
        }

        if case .unit(let val, let id, _) = results[3].value {
            XCTAssertEqual(id, "pixel")
            XCTAssertEqual(val, 144.0, accuracy: 1e-4)
        } else {
            XCTFail("Expected 1 inch in px -> 144 px when ppi = 144, got \(results[3].value)")
        }

        if case .unit(let val, let id, _) = results[5].value {
            XCTAssertEqual(id, "pixel")
            XCTAssertEqual(val, 40.0, accuracy: 1e-4)
        } else {
            XCTFail("Expected 2 rem in px -> 40 px when rem = 20px, got \(results[5].value)")
        }
    }

    // MARK: - P1-4: Section-scoped sum/avg & grandtotal

    func testSectionScopedSumAvgAndGrandTotal() {
        let results = engine.evaluateDocument("""
        # Food
        $10
        $20
        sum
        # Transport
        $30
        $50
        sum
        avg
        grandtotal
        """)

        XCTAssertEqual(results[3].value, .currency(30, "USD"))
        XCTAssertEqual(results[7].value, .currency(80, "USD"))
        XCTAssertEqual(results[8].value, .currency(40, "USD"))
        XCTAssertEqual(results[9].value, .currency(110, "USD"))
        XCTAssertEqual(engine.documentTotal(), .currency(110, "USD"))
    }

    // MARK: - P1-4: Natural Language Tolerance

    func testInlineQuotedCommentsDoNotBreakBase64() {
        XCTAssertEqual(engine.evaluateLine("100 \"rent\" + 50 \"wifi\"").value, .number(150))
        XCTAssertEqual(engine.evaluateLine("$1200 \"rent\" + $300 \"food\"").value, .currency(1500, "USD"))

        // String conversions MUST remain intact
        XCTAssertEqual(engine.evaluateLine("\"hello\" in base64").value, .string("aGVsbG8="))
        XCTAssertEqual(engine.evaluateLine("\"aGVsbG8=\" in decoded").value, .string("hello"))
    }

    func testHarmlessNaturalLanguageLabelsPreserveUndefinedVariables() {
        XCTAssertEqual(engine.evaluateLine("coffee $5 + cake $4").value, .currency(9, "USD"))
        XCTAssertEqual(engine.evaluateLine("rent $1200 + food $300").value, .currency(1500, "USD"))

        // Standalone unknown variables and unknown vars in arithmetic MUST remain undefined
        XCTAssertEqual(engine.evaluateLine("foo").value, .undefined)
        XCTAssertEqual(engine.evaluateLine("foo + 5").value, .undefined)
        XCTAssertEqual(engine.evaluateLine("unknown * 2").value, .undefined)
    }

    // MARK: - P1-4: Offline TimeZone & NSDataDetector Dates

    func testOfflineTimeZoneConversions() {
        // Live timezone queries
        let tokyo = engine.evaluateLine("now in Tokyo")
        XCTAssertTrue(tokyo.formatted.hasSuffix("JST"), "Got: \(tokyo.formatted)")

        let london = engine.evaluateLine("time in London")
        XCTAssertFalse(london.formatted.isEmpty)
        XCTAssertTrue(london.formatted.contains("AM") || london.formatted.contains("PM"))

        let nyc = engine.evaluateLine("now in New York")
        XCTAssertFalse(nyc.formatted.isEmpty)

        // Deterministic fixed-offset conversions
        // 8:30am EST (UTC-5) = 13:30 UTC = 21:30 Beijing (UTC+8) = 9:30 PM CST
        let estToBeijing = engine.evaluateLine("8:30am EST in Beijing")
        XCTAssertEqual(estToBeijing.formatted, "9:30 PM CST")

        // 14:00 UTC to PST (UTC-8) = 6:00 AM PST
        let utcToPst = engine.evaluateLine("14:00 UTC to PST")
        XCTAssertEqual(utcToPst.formatted, "6:00 AM PST")

        // 11 am PST to local
        let pstToLocal = engine.evaluateLine("11 am PST to local")
        XCTAssertFalse(pstToLocal.formatted.isEmpty)

        // Live time refresh detector
        XCTAssertTrue(TimeZoneConverter.containsLiveTimeExpression("now in Tokyo"))
        XCTAssertTrue(TimeZoneConverter.containsLiveTimeExpression("time in London"))
        XCTAssertFalse(TimeZoneConverter.containsLiveTimeExpression("10 + 20\n$50 in EUR"))
    }

    func testNaturalAndISODateParsingWithoutHijackingArithmetic() {
        // ISO date
        let iso = engine.evaluateLine("2026-10-01")
        if case .date(let d) = iso.value {
            let comps = Calendar.current.dateComponents([.year, .month, .day], from: d)
            XCTAssertEqual(comps.year, 2026)
            XCTAssertEqual(comps.month, 10)
            XCTAssertEqual(comps.day, 1)
        } else {
            XCTFail("Expected date for 2026-10-01, got \(iso.value)")
        }

        // Month Day, Year
        let dec = engine.evaluateLine("Dec 25, 2026")
        if case .date(let d) = dec.value {
            let comps = Calendar.current.dateComponents([.year, .month, .day], from: d)
            XCTAssertEqual(comps.year, 2026)
            XCTAssertEqual(comps.month, 12)
            XCTAssertEqual(comps.day, 25)
        } else {
            XCTFail("Expected date for Dec 25, 2026, got \(dec.value)")
        }

        // Natural language via NSDataDetector
        let nextFri = engine.evaluateLine("next friday")
        if case .date = nextFri.value {
            XCTAssertFalse(nextFri.formatted.isEmpty)
        } else {
            XCTFail("Expected date for 'next friday', got \(nextFri.value)")
        }

        // Must NOT hijack pure numbers, arithmetic, or hex/binary/octal literals
        XCTAssertEqual(engine.evaluateLine("2026").value, .number(2026))
        XCTAssertEqual(engine.evaluateLine("2026 - 10 - 1").value, .number(2015))
        XCTAssertEqual(engine.evaluateLine("0xFF").value, .number(255))
        XCTAssertEqual(engine.evaluateLine("0b1010").value, .number(10))
        XCTAssertEqual(engine.evaluateLine("0o17").value, .number(15))
    }

    // MARK: - P1-5: Lossless Parsable String

    func testParsableStringLosslessRoundTrip() {
        let num = engine.evaluateLine("10000 / 3")
        XCTAssertEqual(num.formatted, "3,333.33")
        XCTAssertFalse(num.parsableString.contains(","))
        XCTAssertTrue(num.parsableString.hasPrefix("3333.333333"))

        let cur = engine.evaluateLine("$10000 / 3")
        XCTAssertEqual(cur.formatted, "$3,333.33")
        XCTAssertTrue(cur.parsableString.hasSuffix(" USD"))
        XCTAssertFalse(cur.parsableString.contains(","))
        // Re-parsing parsableString recovers high precision
        let reparsed = engine.evaluateLine("\(cur.parsableString) * 3")
        if case .currency(let val, let code) = reparsed.value {
            XCTAssertEqual(code, "USD")
            XCTAssertEqual(val, 10000.0, accuracy: 1e-6)
        } else {
            XCTFail("Expected currency when re-parsing parsableString")
        }
    }
}
