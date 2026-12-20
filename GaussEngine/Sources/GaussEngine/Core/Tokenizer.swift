import Foundation

/// Converts a raw input string into a sequence of ``Token``s (with optional exact UTF-16 ``NSRange`` spans).
public struct Tokenizer {
    private let definitions: DefinitionLoader

    public init(definitions: DefinitionLoader) {
        self.definitions = definitions
    }

    // MARK: - Public API

    /// Tokenize one line of user input.
    public func tokenize(_ input: String) -> [Token] {
        tokenizeWithSpans(input).map(\.token)
    }

    /// Tokenize one line of user input, returning each token paired with its exact
    /// UTF-16 ``NSRange`` in the original `input` string (compatible with CJK and Emoji).
    public func tokenizeWithSpans(_ input: String) -> [(token: Token, range: NSRange)] {
        let scalars = Array(input.unicodeScalars)
        guard !scalars.isEmpty else { return [] }

        // Precompute cumulative UTF-16 offsets for O(1) exact NSRange creation
        var utf16Offsets = [Int]()
        utf16Offsets.reserveCapacity(scalars.count + 1)
        var offset = 0
        for sc in scalars {
            utf16Offsets.append(offset)
            offset += sc.utf16.count
        }
        utf16Offsets.append(offset)

        func makeRange(_ startScalar: Int, _ endScalar: Int) -> NSRange {
            let loc = utf16Offsets[startScalar]
            let end = utf16Offsets[endScalar]
            return NSRange(location: loc, length: max(0, end - loc))
        }

        // Trim leading and trailing whitespace via scalar indices (preserving original offsets)
        var startIdx = 0
        while startIdx < scalars.count && CharacterSet.whitespaces.contains(scalars[startIdx]) {
            startIdx += 1
        }
        guard startIdx < scalars.count else { return [] }

        var endIdx = scalars.count
        while endIdx > startIdx && CharacterSet.whitespaces.contains(scalars[endIdx - 1]) {
            endIdx -= 1
        }

        // 1. Header: starts with "# " (hash followed by space) or is standalone "#"
        if scalars[startIdx].value == UInt32(UnicodeScalar("#").value) {
            if startIdx + 1 == endIdx {
                // "#" (possibly with trailing spaces, e.g. "# ")
                return [(.header(""), makeRange(startIdx, endIdx))]
            }
            if startIdx + 1 < scalars.count && CharacterSet.whitespaces.contains(scalars[startIdx + 1]) {
                let titleStr = String(String.UnicodeScalarView(scalars[(startIdx + 2)..<endIdx]))
                    .trimmingCharacters(in: .whitespaces)
                return [(.header(titleStr), makeRange(startIdx, endIdx))]
            }
        }

        // 2. Comment: starts with "//"
        if startIdx + 1 < endIdx,
           scalars[startIdx].value == UInt32(UnicodeScalar("/").value),
           scalars[startIdx + 1].value == UInt32(UnicodeScalar("/").value) {
            let text = String(String.UnicodeScalarView(scalars[(startIdx + 2)..<endIdx]))
                .trimmingCharacters(in: .whitespaces)
            return [(.comment(text), makeRange(startIdx, endIdx))]
        }

        // 3. Label: "SomeText: rest" — the part before ":" must be letters/spaces only
        if let colonScalarIdx = (startIdx..<endIdx).first(where: { scalars[$0].value == UInt32(UnicodeScalar(":").value) }) {
            let before = String(String.UnicodeScalarView(scalars[startIdx..<colonScalarIdx]))
                .trimmingCharacters(in: .whitespaces)
            if isValidLabel(before) {
                var results: [(token: Token, range: NSRange)] = [
                    (.label(before), makeRange(startIdx, colonScalarIdx + 1))
                ]
                results.append(contentsOf: tokenizeExpression(
                    scalars: scalars,
                    utf16Offsets: utf16Offsets,
                    from: colonScalarIdx + 1,
                    to: endIdx
                ))
                return results
            }
        }

        // 4. Expression
        return tokenizeExpression(
            scalars: scalars,
            utf16Offsets: utf16Offsets,
            from: startIdx,
            to: endIdx
        )
    }

    // MARK: - Label validation

    /// Returns true when `text` consists only of Unicode letters, spaces, and is non-empty.
    private func isValidLabel(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return text.unicodeScalars.allSatisfy { scalar in
            CharacterSet.letters.union(.whitespaces).contains(scalar)
        }
    }

    // MARK: - Expression tokenizer (character scanner)

    private func tokenizeExpression(
        scalars: [Unicode.Scalar],
        utf16Offsets: [Int],
        from startLimit: Int,
        to endLimit: Int
    ) -> [(token: Token, range: NSRange)] {
        var results: [(token: Token, range: NSRange)] = []
        var idx = startLimit

        func makeRange(_ startScalar: Int, _ endScalar: Int) -> NSRange {
            let loc = utf16Offsets[startScalar]
            let end = utf16Offsets[endScalar]
            return NSRange(location: loc, length: max(0, end - loc))
        }

        while idx < endLimit {
            let sc = scalars[idx]

            // ── Whitespace ────────────────────────────────────────────────
            if CharacterSet.whitespaces.contains(sc) {
                idx += 1
                continue
            }

            // ── Double-quoted string ──────────────────────────────────────
            if sc.value == UInt32(UnicodeScalar("\"").value) {
                let tokenStart = idx
                idx += 1
                var str = ""
                while idx < endLimit && scalars[idx].value != UInt32(UnicodeScalar("\"").value) {
                    str.unicodeScalars.append(scalars[idx])
                    idx += 1
                }
                if idx < endLimit { idx += 1 } // consume closing "
                results.append((.string(str), makeRange(tokenStart, idx)))
                continue
            }

            // ── Hex color: # followed by exactly 6 hex digits ────────────
            if sc.value == UInt32(UnicodeScalar("#").value) {
                let tokenStart = idx
                let remainingCount = endLimit - (idx + 1)
                if remainingCount >= 6 {
                    let hexSlice = scalars[(idx + 1)..<(idx + 7)]
                    let all6Hex  = hexSlice.allSatisfy { isHexDigit($0) }
                    let after6 = idx + 7
                    let notContinued = after6 >= endLimit || !isHexDigit(scalars[after6])
                    if all6Hex && notContinued {
                        let hexStr = String(String.UnicodeScalarView(hexSlice))
                        idx += 7
                        results.append((.hexColor(hexStr), makeRange(tokenStart, idx)))
                        continue
                    }
                }
                // Not a valid hex colour — skip the '#' as unknown
                idx += 1
                continue
            }

            // ── Degree symbols: °C, °F, ° ────────────────────────────────
            if sc.value == 0x00B0 {
                let tokenStart = idx
                idx += 1
                if idx < endLimit {
                    let next = scalars[idx]
                    let isCF = next.value == UInt32(UnicodeScalar("C").value)
                        || next.value == UInt32(UnicodeScalar("c").value)
                        || next.value == UInt32(UnicodeScalar("F").value)
                        || next.value == UInt32(UnicodeScalar("f").value)
                    let notFollowedByLetter = (idx + 1 >= endLimit) || !isLetter(scalars[idx + 1])
                    if isCF && notFollowedByLetter {
                        idx += 1
                        let unitStr = String(String.UnicodeScalarView(scalars[tokenStart..<idx]))
                        results.append((.identifier(unitStr), makeRange(tokenStart, idx)))
                        continue
                    }
                }
                results.append((.identifier("°"), makeRange(tokenStart, idx)))
                continue
            }

            // ── Currency symbols (non-letter symbols only) ───────────────
            if let currencyCode = currencyCodeForScalar(sc) {
                let tokenStart = idx
                idx += 1
                let (value, newIdx) = scanDouble(scalars: scalars, from: idx, limit: endLimit)
                if let v = value {
                    idx = newIdx
                    results.append((.currency(v, currencyCode), makeRange(tokenStart, idx)))
                    let xStart = idx
                    if consumeAttachedMultiplyX(scalars: scalars, at: &idx, limit: endLimit) {
                        results.append((.op(.multiply), makeRange(xStart, idx)))
                    }
                } else {
                    results.append((.identifier(String(sc)), makeRange(tokenStart, idx)))
                }
                continue
            }

            // ── Numbers (digits or leading decimal point, possibly with 0x/0b/0o prefix) ──
            if isDigit(sc) || (
                sc.value == UInt32(UnicodeScalar(".").value)
                && idx + 1 < endLimit
                && isDigit(scalars[idx + 1])
            ) {
                let tokenStart = idx
                // Look for 0x / 0b / 0o prefixes
                if sc.value == UInt32(UnicodeScalar("0").value) && idx + 1 < endLimit {
                    let next = scalars[idx + 1]
                    if next.value == UInt32(UnicodeScalar("x").value) || next.value == UInt32(UnicodeScalar("X").value) {
                        idx += 2
                        let start = idx
                        while idx < endLimit && isHexDigit(scalars[idx]) { idx += 1 }
                        let hexStr = String(String.UnicodeScalarView(scalars[start..<idx]))
                        let value  = Int(hexStr, radix: 16) ?? 0
                        results.append((.hexNumber(value), makeRange(tokenStart, idx)))
                        continue
                    }
                    if next.value == UInt32(UnicodeScalar("b").value) || next.value == UInt32(UnicodeScalar("B").value) {
                        idx += 2
                        let start = idx
                        while idx < endLimit && isBinaryDigit(scalars[idx]) { idx += 1 }
                        let binStr = String(String.UnicodeScalarView(scalars[start..<idx]))
                        let value  = Int(binStr, radix: 2) ?? 0
                        results.append((.binaryNumber(value), makeRange(tokenStart, idx)))
                        continue
                    }
                    if next.value == UInt32(UnicodeScalar("o").value) || next.value == UInt32(UnicodeScalar("O").value) {
                        idx += 2
                        let start = idx
                        while idx < endLimit && isOctalDigit(scalars[idx]) { idx += 1 }
                        let octStr = String(String.UnicodeScalarView(scalars[start..<idx]))
                        let value  = Int(octStr, radix: 8) ?? 0
                        results.append((.octalNumber(value), makeRange(tokenStart, idx)))
                        continue
                    }
                }

                // Regular decimal number
                let (value, newIdx) = scanDouble(scalars: scalars, from: idx, limit: endLimit)
                idx = newIdx
                let numValue = value ?? 0.0

                // Check for percentage immediately after number (no space)
                if idx < endLimit && scalars[idx].value == UInt32(UnicodeScalar("%").value) {
                    idx += 1
                    results.append((.percentage(numValue), makeRange(tokenStart, idx)))
                    continue
                }

                // Check for scale suffix immediately after number (no space)
                if let (scale, afterScale) = scanScaleSuffix(scalars: scalars, from: idx, limit: endLimit) {
                    idx = afterScale
                    results.append((.number(numValue * scale), makeRange(tokenStart, idx)))
                    continue
                }

                results.append((.number(numValue), makeRange(tokenStart, idx)))
                let xStart = idx
                if consumeAttachedMultiplyX(scalars: scalars, at: &idx, limit: endLimit) {
                    results.append((.op(.multiply), makeRange(xStart, idx)))
                }
                continue
            }

            // ── CJK sequences (Chinese operators, keywords, currencies, cities, identifiers) ──
            if isCJK(sc) {
                let tokenStart = idx
                while idx < endLimit && isCJK(scalars[idx]) {
                    idx += 1
                }
                emitCJKTokens(
                    scalars: scalars,
                    from: tokenStart,
                    to: idx,
                    makeRange: makeRange,
                    into: &results
                )
                continue
            }

            // ── Letter sequences (keywords, identifiers, rgb, scales) ─────
            if isLetter(sc) {
                let tokenStart = idx
                while idx < endLimit && !isCJK(scalars[idx]) && (isLetter(scalars[idx]) || isDigit(scalars[idx]) || isSuperscript(scalars[idx])) {
                    idx += 1
                }
                let word = String(String.UnicodeScalarView(scalars[tokenStart..<idx]))

                // Standalone multiplication 'x'/'X' between value tokens (e.g., "5 x 4", "(2+1) x 3")
                // without interfering with variable names like "x = 5" or "x + 1".
                if (word == "x" || word == "X"),
                   isValueEndingToken(results.last?.token),
                   isNextScalarValueStart(scalars: scalars, from: idx, limit: endLimit) {
                    results.append((.op(.multiply), makeRange(tokenStart, idx)))
                    continue
                }

                // Special case: rgb(R, G, B)
                if word.lowercased() == "rgb" {
                    if idx < endLimit && scalars[idx].value == UInt32(UnicodeScalar("(").value) {
                        if let (r, g, b, afterRgb) = scanRgb(scalars: scalars, from: idx, limit: endLimit) {
                            idx = afterRgb
                            results.append((.rgbColor(r, g, b), makeRange(tokenStart, idx)))
                            continue
                        }
                    }
                }

                // Try multi-word operators first (e.g., "multiplied by", "divided by")
                if let (keyword, afterKeyword) = tryMatchMultiWordOperator(
                    word: word, scalars: scalars, from: idx, limit: endLimit
                ) {
                    idx = afterKeyword
                    results.append((keyword, makeRange(tokenStart, idx)))
                    continue
                }

                // Single-word keyword check (in, to, as, of, on, off, from, times, plus, minus, divide)
                if let kw = keywordFor(word) {
                    results.append((.keyword(kw), makeRange(tokenStart, idx)))
                    continue
                }

                if let (phrase, afterPhrase) = tryMatchMultiWordVariant(
                    word: word, scalars: scalars, from: idx, limit: endLimit
                ) {
                    idx = afterPhrase
                    results.append((.identifier(phrase), makeRange(tokenStart, idx)))
                    continue
                }

                // Scale suffix: "billion", "million", "thousand" — only when previous token is a number.
                if let multiplier = definitions.scales[word] {
                    if let last = results.last, case .number(let prev) = last.token {
                        let mergedRange = NSRange(
                            location: last.range.location,
                            length: max(0, utf16Offsets[idx] - last.range.location)
                        )
                        results[results.count - 1] = (.number(prev * multiplier), mergedRange)
                        continue
                    }
                }

                // Natural language operators from definitions (single-word ones)
                if let op = definitions.operators[word.lowercased()] {
                    results.append((.op(op), makeRange(tokenStart, idx)))
                    continue
                }

                results.append((.identifier(word), makeRange(tokenStart, idx)))
                continue
            }

            // ── Operators and punctuation ─────────────────────────────────
            let tokenStart = idx

            if sc.value == UInt32(UnicodeScalar("+").value) {
                if idx + 1 < endLimit && scalars[idx + 1].value == UInt32(UnicodeScalar("=").value) {
                    idx += 2
                    results.append((.compoundAssignment(.add), makeRange(tokenStart, idx)))
                } else {
                    idx += 1
                    results.append((.op(.add), makeRange(tokenStart, idx)))
                }
                continue
            }
            if sc.value == UInt32(UnicodeScalar("-").value) {
                if idx + 1 < endLimit && scalars[idx + 1].value == UInt32(UnicodeScalar("=").value) {
                    idx += 2
                    results.append((.compoundAssignment(.subtract), makeRange(tokenStart, idx)))
                } else {
                    idx += 1
                    results.append((.op(.subtract), makeRange(tokenStart, idx)))
                }
                continue
            }
            if sc.value == UInt32(UnicodeScalar("*").value) {
                if idx + 1 < endLimit && scalars[idx + 1].value == UInt32(UnicodeScalar("=").value) {
                    idx += 2
                    results.append((.compoundAssignment(.multiply), makeRange(tokenStart, idx)))
                } else {
                    idx += 1
                    results.append((.op(.multiply), makeRange(tokenStart, idx)))
                }
                continue
            }
            if sc.value == UInt32(UnicodeScalar("/").value) {
                if idx + 1 < endLimit && scalars[idx + 1].value == UInt32(UnicodeScalar("=").value) {
                    idx += 2
                    results.append((.compoundAssignment(.divide), makeRange(tokenStart, idx)))
                } else {
                    idx += 1
                    results.append((.op(.divide), makeRange(tokenStart, idx)))
                }
                continue
            }
            if sc.value == UInt32(UnicodeScalar("^").value) {
                idx += 1
                results.append((.op(.power), makeRange(tokenStart, idx)))
                continue
            }
            if sc.value == UInt32(UnicodeScalar("%").value) {
                idx += 1
                results.append((.op(.mod), makeRange(tokenStart, idx)))
                continue
            }
            if sc.value == UInt32(UnicodeScalar("=").value) {
                idx += 1
                results.append((.assignment, makeRange(tokenStart, idx)))
                continue
            }
            if sc.value == UInt32(UnicodeScalar("(").value) {
                idx += 1
                results.append((.leftParen, makeRange(tokenStart, idx)))
                continue
            }
            if sc.value == UInt32(UnicodeScalar(")").value) {
                idx += 1
                results.append((.rightParen, makeRange(tokenStart, idx)))
                continue
            }
            if sc.value == UInt32(UnicodeScalar(",").value) {
                idx += 1
                results.append((.comma, makeRange(tokenStart, idx)))
                continue
            }

            // Unicode arithmetic operators: × (U+00D7), ÷ (U+00F7), − (U+2212)
            if sc.value == 0x00D7 {
                idx += 1
                results.append((.op(.multiply), makeRange(tokenStart, idx)))
                continue
            }
            if sc.value == 0x00F7 {
                idx += 1
                results.append((.op(.divide), makeRange(tokenStart, idx)))
                continue
            }
            if sc.value == 0x2212 {
                idx += 1
                results.append((.op(.subtract), makeRange(tokenStart, idx)))
                continue
            }

            // Skip unknown characters
            idx += 1
        }

        return results
    }

    // MARK: - Scanning helpers

    private func consumeAttachedMultiplyX(scalars: [Unicode.Scalar], at idx: inout Int, limit: Int) -> Bool {
        guard idx < limit else { return false }
        let sc = scalars[idx]
        guard sc.value == UInt32(UnicodeScalar("x").value) || sc.value == UInt32(UnicodeScalar("X").value) else {
            return false
        }
        let nextIdx = idx + 1
        guard nextIdx < limit else { return false }
        let next = scalars[nextIdx]
        let followedByValue = isDigit(next)
            || (next.value == UInt32(UnicodeScalar(".").value) && nextIdx + 1 < limit && isDigit(scalars[nextIdx + 1]))
            || next.value == UInt32(UnicodeScalar("(").value)
        guard followedByValue else { return false }
        idx += 1
        return true
    }

    private func isValueEndingToken(_ token: Token?) -> Bool {
        guard let token = token else { return false }
        switch token {
        case .number, .hexNumber, .binaryNumber, .octalNumber, .currency, .rightParen:
            return true
        default:
            return false
        }
    }

    private func isNextScalarValueStart(scalars: [Unicode.Scalar], from start: Int, limit: Int) -> Bool {
        var peek = start
        while peek < limit && CharacterSet.whitespaces.contains(scalars[peek]) {
            peek += 1
        }
        guard peek < limit else { return false }
        let sc = scalars[peek]
        if isDigit(sc) { return true }
        if sc.value == UInt32(UnicodeScalar(".").value),
           peek + 1 < limit,
           isDigit(scalars[peek + 1]) {
            return true
        }
        if sc.value == UInt32(UnicodeScalar("(").value) { return true }
        if currencyCodeForScalar(sc) != nil { return true }
        return false
    }

    private func scanDouble(scalars: [Unicode.Scalar], from start: Int, limit: Int) -> (Double?, Int) {
        var idx = start
        var str = ""
        while idx < limit && isDigit(scalars[idx]) {
            str.unicodeScalars.append(scalars[idx])
            idx += 1
        }
        if !str.isEmpty && str.count <= 3 {
            while idx < limit
                && scalars[idx].value == UInt32(UnicodeScalar(",").value)
                && idx + 3 < limit
                && isDigit(scalars[idx + 1])
                && isDigit(scalars[idx + 2])
                && isDigit(scalars[idx + 3])
                && (idx + 4 >= limit || !isDigit(scalars[idx + 4])) {
                str.unicodeScalars.append(scalars[idx + 1])
                str.unicodeScalars.append(scalars[idx + 2])
                str.unicodeScalars.append(scalars[idx + 3])
                idx += 4
            }
        }
        if idx < limit && scalars[idx].value == UInt32(UnicodeScalar(".").value) {
            if idx + 1 < limit && isDigit(scalars[idx + 1]) {
                str.unicodeScalars.append(scalars[idx])
                idx += 1
                while idx < limit && isDigit(scalars[idx]) {
                    str.unicodeScalars.append(scalars[idx])
                    idx += 1
                }
            }
        }
        guard !str.isEmpty, let value = Double(str) else {
            return (nil, start)
        }
        return (value, idx)
    }

    private func scanScaleSuffix(scalars: [Unicode.Scalar], from start: Int, limit: Int) -> (Double, Int)? {
        guard start < limit, isLetter(scalars[start]), !isCJK(scalars[start]) else { return nil }
        var idx = start
        while idx < limit && isLetter(scalars[idx]) && !isCJK(scalars[idx]) { idx += 1 }
        let word = String(String.UnicodeScalarView(scalars[start..<idx]))
        if let multiplier = definitions.scales[word] {
            return (multiplier, idx)
        }
        return nil
    }

    private func scanRgb(scalars: [Unicode.Scalar], from parenIdx: Int, limit: Int) -> (Int, Int, Int, Int)? {
        var idx = parenIdx + 1
        while idx < limit && CharacterSet.whitespaces.contains(scalars[idx]) { idx += 1 }
        guard let (r, idx2) = scanInt(scalars: scalars, from: idx, limit: limit) else { return nil }
        var i = idx2
        while i < limit && CharacterSet.whitespaces.contains(scalars[i]) { i += 1 }
        guard i < limit && scalars[i].value == UInt32(UnicodeScalar(",").value) else { return nil }
        i += 1
        while i < limit && CharacterSet.whitespaces.contains(scalars[i]) { i += 1 }
        guard let (g, idx3) = scanInt(scalars: scalars, from: i, limit: limit) else { return nil }
        i = idx3
        while i < limit && CharacterSet.whitespaces.contains(scalars[i]) { i += 1 }
        guard i < limit && scalars[i].value == UInt32(UnicodeScalar(",").value) else { return nil }
        i += 1
        while i < limit && CharacterSet.whitespaces.contains(scalars[i]) { i += 1 }
        guard let (b, idx4) = scanInt(scalars: scalars, from: i, limit: limit) else { return nil }
        i = idx4
        while i < limit && CharacterSet.whitespaces.contains(scalars[i]) { i += 1 }
        guard i < limit && scalars[i].value == UInt32(UnicodeScalar(")").value) else { return nil }
        i += 1
        return (r, g, b, i)
    }

    private func scanInt(scalars: [Unicode.Scalar], from start: Int, limit: Int) -> (Int, Int)? {
        var idx = start
        var str = ""
        while idx < limit && isDigit(scalars[idx]) {
            str.unicodeScalars.append(scalars[idx])
            idx += 1
        }
        guard !str.isEmpty, let value = Int(str) else { return nil }
        return (value, idx)
    }

    // MARK: - Keyword / operator mapping

    private func chineseOperatorFor(_ word: String) -> Operator? {
        switch word {
        case "加": return .add
        case "减": return .subtract
        case "乘", "乘以": return .multiply
        case "除", "除以": return .divide
        default: return nil
        }
    }

    private func chineseKeywordFor(_ word: String) -> Keyword? {
        switch word {
        case "换成", "转成", "转", "等于多少": return .in
        case "的": return .of
        default: return nil
        }
    }

    /// Emits tokens with exact UTF-16 ranges for a contiguous CJK scalar slice.
    /// Supports both spaced Chinese (`100 美元 换成 人民币`, `10 加 20`) and compact unspaced
    /// Chinese conversions (`100美元换成人民币`, `现在换成东京`).
    private func emitCJKTokens(
        scalars: [Unicode.Scalar],
        from start: Int,
        to end: Int,
        makeRange: (Int, Int) -> NSRange,
        into results: inout [(token: Token, range: NSRange)]
    ) {
        let word = String(String.UnicodeScalarView(scalars[start..<end]))

        if let op = chineseOperatorFor(word) {
            results.append((.op(op), makeRange(start, end)))
            return
        }
        if let kw = chineseKeywordFor(word) {
            results.append((.keyword(kw), makeRange(start, end)))
            return
        }

        // Preserve exact matches for known currencies, units, timezones, and special tokens
        let lower = word.lowercased()
        if definitions.currencyByVariant[lower] != nil
            || definitions.lookupUnit(variant: word) != nil
            || TimeZoneConverter.isKnownLocation(word)
            || SpecialToken.from(identifier: word) != nil {
            results.append((.identifier(word), makeRange(start, end)))
            return
        }

        // Check for compact unspaced conversion patterns such as "美元换成人民币" or "现在换成东京"
        let conversionKeywords: [[Unicode.Scalar]] = [
            Array("等于多少".unicodeScalars),
            Array("换成".unicodeScalars),
            Array("转成".unicodeScalars),
            Array("转".unicodeScalars),
        ]
        for kwScalars in conversionKeywords {
            let kwLen = kwScalars.count
            guard (end - start) > kwLen else { continue }
            for pos in start...(end - kwLen) {
                var matched = true
                for offset in 0..<kwLen {
                    if scalars[pos + offset] != kwScalars[offset] {
                        matched = false
                        break
                    }
                }
                guard matched else { continue }
                let rightStart = pos + kwLen
                guard rightStart < end else { continue }
                let rightWord = String(String.UnicodeScalarView(scalars[rightStart..<end]))
                let rightLower = rightWord.lowercased()
                let isKnownTarget = definitions.currencyByVariant[rightLower] != nil
                    || definitions.lookupUnit(variant: rightWord) != nil
                    || TimeZoneConverter.isKnownLocation(rightWord)
                guard isKnownTarget else { continue }

                if pos > start {
                    let leftWord = String(String.UnicodeScalarView(scalars[start..<pos]))
                    results.append((.identifier(leftWord), makeRange(start, pos)))
                }
                results.append((.keyword(.in), makeRange(pos, rightStart)))
                results.append((.identifier(rightWord), makeRange(rightStart, end)))
                return
            }
        }

        results.append((.identifier(word), makeRange(start, end)))
    }

    private func keywordFor(_ word: String) -> Keyword? {
        switch word.lowercased() {
        case "in":     return .in
        case "to":     return .to
        case "as":     return .as
        case "of":     return .of
        case "on":     return .on
        case "off":    return .off
        case "from":   return .from
        case "times":  return .times
        case "plus":   return .plus
        case "minus":  return .minus
        case "divide": return .divide
        default:       return nil
        }
    }

    private func tryMatchMultiWordOperator(
        word: String,
        scalars: [Unicode.Scalar],
        from afterFirstWord: Int,
        limit: Int
    ) -> (Token, Int)? {
        var peek = afterFirstWord
        while peek < limit && CharacterSet.whitespaces.contains(scalars[peek]) { peek += 1 }
        guard peek < limit && isLetter(scalars[peek]) else { return nil }

        let secondStart = peek
        while peek < limit && isLetter(scalars[peek]) { peek += 1 }
        let secondWord = String(String.UnicodeScalarView(scalars[secondStart..<peek]))

        let multiWord = "\(word.lowercased()) \(secondWord.lowercased())"
        if let op = definitions.operators[multiWord] {
            return (.op(op), peek)
        }
        return nil
    }

    private func tryMatchMultiWordVariant(
        word: String,
        scalars: [Unicode.Scalar],
        from afterFirstWord: Int,
        limit: Int
    ) -> (String, Int)? {
        var words = [word]
        var ends = [afterFirstWord]
        var peek = afterFirstWord

        for _ in 0..<4 {
            while peek < limit && CharacterSet.whitespaces.contains(scalars[peek]) { peek += 1 }
            guard peek < limit && isLetter(scalars[peek]) else { break }
            let start = peek
            while peek < limit && (isLetter(scalars[peek]) || isDigit(scalars[peek]) || isSuperscript(scalars[peek])) {
                peek += 1
            }
            let next = String(String.UnicodeScalarView(scalars[start..<peek]))
            if let kw = keywordFor(next), kw != .in { break }
            words.append(next)
            ends.append(peek)
        }

        guard words.count >= 2 else { return nil }

        for i in stride(from: words.count, through: 2, by: -1) {
            let phrase = words[0..<i].joined(separator: " ")
            let lower = phrase.lowercased()
            if definitions.currencyByVariant[lower] != nil
                || definitions.unitsByVariant[lower] != nil
                || TimeZoneConverter.isKnownLocation(phrase) {
                return (phrase, ends[i - 1])
            }
        }
        return nil
    }

    // MARK: - Currency symbol lookup

    /// Returns the currency code for a non-letter single-scalar currency symbol (e.g. $, €, £, ¥, ₿),
    /// or nil. Never matches letters so identifiers like `m2`, `R`, `L`, `K` are never hijacked.
    private func currencyCodeForScalar(_ sc: Unicode.Scalar) -> String? {
        guard !isLetter(sc) else { return nil }
        if sc.value == 0x20BF { return "BTC" } // ₿
        let str = String(sc)
        for currency in definitions.currencies {
            if currency.symbol == str {
                return currency.code
            }
        }
        return nil
    }

    // MARK: - Character classification

    private func isDigit(_ sc: Unicode.Scalar) -> Bool {
        sc.value >= UInt32(UnicodeScalar("0").value) && sc.value <= UInt32(UnicodeScalar("9").value)
    }

    private func isLetter(_ sc: Unicode.Scalar) -> Bool {
        CharacterSet.letters.contains(sc)
    }

    private func isCJK(_ sc: Unicode.Scalar) -> Bool {
        let v = sc.value
        return (0x4E00...0x9FFF).contains(v)
            || (0x3400...0x4DBF).contains(v)
            || (0xF900...0xFAFF).contains(v)
    }

    private func isSuperscript(_ sc: Unicode.Scalar) -> Bool {
        sc.value == 0x00B2 || sc.value == 0x00B3 // ² and ³
    }

    private func isHexDigit(_ sc: Unicode.Scalar) -> Bool {
        isDigit(sc)
        || (sc.value >= UInt32(UnicodeScalar("a").value) && sc.value <= UInt32(UnicodeScalar("f").value))
        || (sc.value >= UInt32(UnicodeScalar("A").value) && sc.value <= UInt32(UnicodeScalar("F").value))
    }

    private func isBinaryDigit(_ sc: Unicode.Scalar) -> Bool {
        sc.value == UInt32(UnicodeScalar("0").value) || sc.value == UInt32(UnicodeScalar("1").value)
    }

    private func isOctalDigit(_ sc: Unicode.Scalar) -> Bool {
        sc.value >= UInt32(UnicodeScalar("0").value) && sc.value <= UInt32(UnicodeScalar("7").value)
    }
}
