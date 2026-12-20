import Foundation

// MARK: - CurrencyDefinition

/// A currency definition loaded from currencies.json.
public struct CurrencyDefinition: Codable, Equatable {
    public let code: String
    public let symbol: String
    public let variants: [String]
    public let format: String
    /// Optional symbol position: `"prefix"` (default) or `"suffix"`.
    public let symbolPosition: String?

    public init(
        code: String,
        symbol: String,
        variants: [String],
        format: String,
        symbolPosition: String? = nil
    ) {
        self.code = code
        self.symbol = symbol
        self.variants = variants
        self.format = format
        self.symbolPosition = symbolPosition
    }
}

// MARK: - PrefixDefinition

/// A metric (SI) or binary (IEC) prefix definition loaded from prefixes.json.
public struct PrefixDefinition: Codable, Equatable {
    public let prefix: String
    public let symbol: String
    public let factor: Double

    public init(prefix: String, symbol: String, factor: Double) {
        self.prefix = prefix
        self.symbol = symbol
        self.factor = factor
    }
}

// MARK: - DefinitionLoaderError

public enum DefinitionLoaderError: Error, CustomStringConvertible {
    case fileNotFound(String)
    case decodingFailed(String, Error)
    case invalidOperator(String)

    public var description: String {
        switch self {
        case .fileNotFound(let name):
            return "Definition file not found: \(name)"
        case .decodingFailed(let name, let error):
            return "Failed to decode \(name): \(error)"
        case .invalidOperator(let raw):
            return "Unknown operator string '\(raw)' in operators.json"
        }
    }
}

// MARK: - Private Codable helpers

private struct UnitCategoriesFile: Decodable {
    let categories: [UnitCategory]
}

private struct PrefixesFile: Decodable {
    let si: [PrefixDefinition]
    let iec: [PrefixDefinition]
}

private struct OperatorEntry: Decodable {
    let word: String
    let op: String
}

private struct OperatorsFile: Decodable {
    let operators: [OperatorEntry]
}

private struct FunctionsFile: Decodable {
    let functions: [String]
}

private struct ScaleEntry: Decodable {
    let word: String
    let multiplier: Double
}

private struct ScalesFile: Decodable {
    let scales: [ScaleEntry]
}

private struct CurrenciesFile: Decodable {
    let currencies: [CurrencyDefinition]
}

// MARK: - DefinitionLoader

/// Loads and indexes all JSON definition files for the Gauss calculation engine.
public final class DefinitionLoader {

    // MARK: Loaded data

    /// All unit categories with their unit definitions (including dynamically prefixed units).
    public let unitCategories: [UnitCategory]

    /// SI metric prefixes loaded from prefixes.json.
    public let siPrefixes: [PrefixDefinition]

    /// IEC binary prefixes loaded from prefixes.json.
    public let iecPrefixes: [PrefixDefinition]

    /// Map from natural-language words to operator IDs (e.g. "plus" → .add).
    public let operators: [String: Operator]

    /// Set of known function names (e.g. "sin", "cos").
    public let functions: Set<String>

    /// Map from scale words to multipliers (e.g. "k" → 1000).
    public let scales: [String: Double]

    /// All currency definitions.
    public let currencies: [CurrencyDefinition]

    // MARK: Lookup caches

    /// Case-insensitive map from any variant string to its (UnitDefinition, UnitCategory) pair.
    public let unitsByVariant: [String: (UnitDefinition, UnitCategory)]

    /// Case-sensitive map from exact unit symbols/variants to (UnitDefinition, UnitCategory),
    /// enabling case-distinguished SI prefixes like `Mm` (megameter) vs `mm` (millimeter).
    public let unitsByExactVariant: [String: (UnitDefinition, UnitCategory)]

    /// Map from canonical unit id to its (UnitDefinition, UnitCategory) pair.
    public let unitsById: [String: (UnitDefinition, UnitCategory)]

    /// Map from currency symbol to its CurrencyDefinition (first definition wins).
    public let currencyBySymbol: [String: CurrencyDefinition]

    /// Map from currency code (uppercase) to its CurrencyDefinition.
    public let currencyByCode: [String: CurrencyDefinition]

    /// Case-insensitive map from any currency variant string to its CurrencyDefinition (first definition wins).
    public let currencyByVariant: [String: CurrencyDefinition]

    // MARK: Init

    /// Creates a DefinitionLoader by reading all JSON files from the given bundle.
    /// Uses the GaussEngine module bundle by default.
    public convenience init() throws {
        try self.init(bundle: .module)
    }

    /// Creates a DefinitionLoader by reading all JSON files from the given bundle.
    /// - Parameter bundle: The bundle that contains the Resources/definitions/ directory.
    public init(bundle: Bundle) throws {
        let rawUnitCategories = try DefinitionLoader.loadUnitCategories(bundle: bundle)
        let prefixesFile      = try DefinitionLoader.loadPrefixes(bundle: bundle)
        let operators         = try DefinitionLoader.loadOperators(bundle: bundle)
        let functions         = try DefinitionLoader.loadFunctions(bundle: bundle)
        let scales            = try DefinitionLoader.loadScales(bundle: bundle)
        let currencies        = try DefinitionLoader.loadCurrencies(bundle: bundle)

        self.siPrefixes = prefixesFile.si
        self.iecPrefixes = prefixesFile.iec
        self.operators  = operators
        self.functions  = functions
        self.scales     = scales
        self.currencies = currencies

        // Build currency caches first (first definition wins for shared symbols/variants)
        var bySymbol: [String: CurrencyDefinition] = [:]
        var byCode: [String: CurrencyDefinition] = [:]
        var byCurrencyVariant: [String: CurrencyDefinition] = [:]
        for currency in currencies {
            if bySymbol[currency.symbol] == nil {
                bySymbol[currency.symbol] = currency
            }
            if byCode[currency.code.uppercased()] == nil {
                byCode[currency.code.uppercased()] = currency
            }
            for variant in currency.variants {
                let lower = variant.lowercased()
                if byCurrencyVariant[lower] == nil {
                    byCurrencyVariant[lower] = currency
                }
            }
        }
        self.currencyBySymbol = bySymbol
        self.currencyByCode   = byCode
        self.currencyByVariant = byCurrencyVariant

        // Build initial explicit unit caches (first definition wins so e.g. length.point keeps "pt")
        var byVariant: [String: (UnitDefinition, UnitCategory)] = [:]
        var byExactVariant: [String: (UnitDefinition, UnitCategory)] = [:]
        var byId: [String: (UnitDefinition, UnitCategory)] = [:]
        var explicitUnitIds = Set<String>()
        var explicitLowerVariants = Set<String>()

        for category in rawUnitCategories {
            for unit in category.units {
                explicitUnitIds.insert(unit.id)
                if byId[unit.id] == nil {
                    byId[unit.id] = (unit, category)
                }
                for variant in unit.variants {
                    let lower = variant.lowercased()
                    explicitLowerVariants.insert(lower)
                    if byVariant[lower] == nil {
                        byVariant[lower] = (unit, category)
                    }
                    if byExactVariant[variant] == nil {
                        byExactVariant[variant] = (unit, category)
                    }
                }
            }
        }

        // Protected words that dynamically prefixed units must never claim
        var reservedLower = Set<String>([
            "in", "to", "as", "of", "on", "off", "from", "times", "plus", "minus", "divide",
            "m", "g", "l", "s", "b", "d", "h", "t", "k", "c", "f", "e", "pi",
            "am", "pm", "and", "or", "is", "a", "at", "by", "per", "what", "between",
            "random", "midpoint", "time", "sum", "total", "avg", "average", "grandtotal",
            "prev", "today", "tomorrow", "yesterday", "now", "local", "utc", "gmt",
            "pt", "px", "em", "rem", "pc"
        ])
        reservedLower.formUnion(explicitLowerVariants)
        reservedLower.formUnion(byCurrencyVariant.keys)
        reservedLower.formUnion(operators.keys.map { $0.lowercased() })
        reservedLower.formUnion(functions.map { $0.lowercased() })
        reservedLower.formUnion(scales.keys.map { $0.lowercased() })

        // Derive prefixed units for prefixable base units
        struct PrefixableSpec {
            let categoryName: String
            let baseId: String
            let baseToBase: Double
            let nameRoots: [String]
            let symbolRoot: String
            let prefixes: [PrefixDefinition]
            /// Keep `time` category's explicit `.units` list unchanged for existing schema tests,
            /// while still registering derived time units in `unitsByVariant` and `unitsById`.
            let appendToCategoryUnits: Bool
        }

        let dataSIPrefixes = prefixesFile.si.filter { $0.factor >= 1e3 }
        let specs: [PrefixableSpec] = [
            PrefixableSpec(
                categoryName: "length",
                baseId: "meter",
                baseToBase: 1.0,
                nameRoots: ["meter", "meters", "metre", "metres"],
                symbolRoot: "m",
                prefixes: prefixesFile.si,
                appendToCategoryUnits: true
            ),
            PrefixableSpec(
                categoryName: "weight",
                baseId: "gram",
                baseToBase: 1.0,
                nameRoots: ["gram", "grams", "gramme", "grammes"],
                symbolRoot: "g",
                prefixes: prefixesFile.si,
                appendToCategoryUnits: true
            ),
            PrefixableSpec(
                categoryName: "volume",
                baseId: "litre",
                baseToBase: 1.0,
                nameRoots: ["litre", "litres", "liter", "liters"],
                symbolRoot: "L",
                prefixes: prefixesFile.si,
                appendToCategoryUnits: true
            ),
            PrefixableSpec(
                categoryName: "data",
                baseId: "byte",
                baseToBase: 1.0,
                nameRoots: ["byte", "bytes"],
                symbolRoot: "B",
                prefixes: dataSIPrefixes + prefixesFile.iec,
                appendToCategoryUnits: true
            ),
            PrefixableSpec(
                categoryName: "data",
                baseId: "bit",
                baseToBase: 0.125,
                nameRoots: ["bit", "bits"],
                symbolRoot: "bit",
                prefixes: dataSIPrefixes + prefixesFile.iec,
                appendToCategoryUnits: true
            ),
            PrefixableSpec(
                categoryName: "time",
                baseId: "second",
                baseToBase: 1.0,
                nameRoots: ["second", "seconds"],
                symbolRoot: "s",
                prefixes: prefixesFile.si,
                appendToCategoryUnits: false
            ),
        ]

        var derivedByCategory: [String: [UnitDefinition]] = [:]
        var exactSymbolsToRegister: [(String, UnitDefinition, String)] = []
        var lowerVariantsTaken = reservedLower

        for spec in specs {
            guard let baseCategory = rawUnitCategories.first(where: { $0.category == spec.categoryName }) else {
                continue
            }
            for prefixDef in spec.prefixes {
                let derivedId = "\(prefixDef.prefix)\(spec.baseId)"
                // Never override an explicit unit defined in units.json
                if explicitUnitIds.contains(derivedId) || byId[derivedId] != nil {
                    continue
                }

                let symbol = "\(prefixDef.symbol)\(spec.symbolRoot)"
                var candidateVariants = spec.nameRoots.map { "\(prefixDef.prefix)\($0)" }
                candidateVariants.append(symbol)
                if prefixDef.symbol == "μ" {
                    candidateVariants.append("u\(spec.symbolRoot)")
                }

                var safeVariants: [String] = []
                var seenInUnit = Set<String>()
                for variant in candidateVariants {
                    let lower = variant.lowercased()
                    guard !seenInUnit.contains(lower) else { continue }
                    if !lowerVariantsTaken.contains(lower) {
                        safeVariants.append(variant)
                        seenInUnit.insert(lower)
                        lowerVariantsTaken.insert(lower)
                    }
                }

                guard !safeVariants.isEmpty else { continue }

                let derivedUnit = UnitDefinition(
                    id: derivedId,
                    variants: safeVariants,
                    format: symbol,
                    toBase: spec.baseToBase * prefixDef.factor
                )

                if spec.appendToCategoryUnits {
                    derivedByCategory[spec.categoryName, default: []].append(derivedUnit)
                }

                // Register case-sensitive exact symbol when lowercase collided (e.g. Mm vs mm, Mg vs mg, Ms vs ms)
                if !safeVariants.contains(symbol) && byExactVariant[symbol] == nil && !reservedLower.contains(symbol) {
                    exactSymbolsToRegister.append((symbol, derivedUnit, spec.categoryName))
                }

                // Register immediately for categories that do not mutate unitCategories (e.g. time)
                if !spec.appendToCategoryUnits {
                    byId[derivedUnit.id] = (derivedUnit, baseCategory)
                    for variant in derivedUnit.variants {
                        let lower = variant.lowercased()
                        if byVariant[lower] == nil {
                            byVariant[lower] = (derivedUnit, baseCategory)
                        }
                        if byExactVariant[variant] == nil {
                            byExactVariant[variant] = (derivedUnit, baseCategory)
                        }
                    }
                }
            }
        }

        // Rebuild final unitCategories with appended derived units
        let finalCategories: [UnitCategory] = rawUnitCategories.map { category in
            if let extras = derivedByCategory[category.category], !extras.isEmpty {
                return UnitCategory(
                    category: category.category,
                    base: category.base,
                    units: category.units + extras
                )
            }
            return category
        }
        self.unitCategories = finalCategories

        // Refresh category references in byId / byVariant / byExactVariant for updated categories
        for category in finalCategories {
            for unit in category.units {
                byId[unit.id] = (unit, category)
                for variant in unit.variants {
                    let lower = variant.lowercased()
                    if let existing = byVariant[lower] {
                        if existing.0.id == unit.id && existing.1.category == category.category {
                            byVariant[lower] = (unit, category)
                        }
                    } else {
                        byVariant[lower] = (unit, category)
                    }
                    if let existingExact = byExactVariant[variant] {
                        if existingExact.0.id == unit.id && existingExact.1.category == category.category {
                            byExactVariant[variant] = (unit, category)
                        }
                    } else {
                        byExactVariant[variant] = (unit, category)
                    }
                }
            }
        }

        for (symbol, unit, catName) in exactSymbolsToRegister {
            if let cat = finalCategories.first(where: { $0.category == catName }),
               byExactVariant[symbol] == nil {
                byExactVariant[symbol] = (unit, cat)
            }
        }

        self.unitsByVariant = byVariant
        self.unitsByExactVariant = byExactVariant
        self.unitsById = byId
    }

    /// Resolves a unit variant string, preferring exact-case symbol match (for e.g. `Mm` vs `mm`)
    /// before falling back to case-insensitive lookup.
    public func lookupUnit(variant: String) -> (UnitDefinition, UnitCategory)? {
        if let exact = unitsByExactVariant[variant] {
            return exact
        }
        return unitsByVariant[variant.lowercased()]
    }

    // MARK: - Private Loaders

    private static func loadUnitCategories(bundle: Bundle) throws -> [UnitCategory] {
        let data = try loadData(named: "units", bundle: bundle)
        do {
            let file = try JSONDecoder().decode(UnitCategoriesFile.self, from: data)
            return file.categories
        } catch {
            throw DefinitionLoaderError.decodingFailed("units.json", error)
        }
    }

    private static func loadPrefixes(bundle: Bundle) throws -> PrefixesFile {
        let data = try loadData(named: "prefixes", bundle: bundle)
        do {
            return try JSONDecoder().decode(PrefixesFile.self, from: data)
        } catch {
            throw DefinitionLoaderError.decodingFailed("prefixes.json", error)
        }
    }

    private static func loadOperators(bundle: Bundle) throws -> [String: Operator] {
        let data = try loadData(named: "operators", bundle: bundle)
        let file: OperatorsFile
        do {
            file = try JSONDecoder().decode(OperatorsFile.self, from: data)
        } catch {
            throw DefinitionLoaderError.decodingFailed("operators.json", error)
        }

        var result: [String: Operator] = [:]
        for entry in file.operators {
            guard let op = Operator(rawValue: entry.op) else {
                throw DefinitionLoaderError.invalidOperator(entry.op)
            }
            result[entry.word] = op
        }
        return result
    }

    private static func loadFunctions(bundle: Bundle) throws -> Set<String> {
        let data = try loadData(named: "functions", bundle: bundle)
        do {
            let file = try JSONDecoder().decode(FunctionsFile.self, from: data)
            return Set(file.functions)
        } catch {
            throw DefinitionLoaderError.decodingFailed("functions.json", error)
        }
    }

    private static func loadScales(bundle: Bundle) throws -> [String: Double] {
        let data = try loadData(named: "scales", bundle: bundle)
        let file: ScalesFile
        do {
            file = try JSONDecoder().decode(ScalesFile.self, from: data)
        } catch {
            throw DefinitionLoaderError.decodingFailed("scales.json", error)
        }

        var result: [String: Double] = [:]
        for entry in file.scales {
            result[entry.word] = entry.multiplier
        }
        return result
    }

    private static func loadCurrencies(bundle: Bundle) throws -> [CurrencyDefinition] {
        let data = try loadData(named: "currencies", bundle: bundle)
        do {
            let file = try JSONDecoder().decode(CurrenciesFile.self, from: data)
            return file.currencies
        } catch {
            throw DefinitionLoaderError.decodingFailed("currencies.json", error)
        }
    }

    /// Loads raw Data for a JSON definition file from the bundle.
    /// SPM's `.process("Resources")` flattens subdirectories, so files land at the bundle root.
    private static func loadData(named name: String, bundle: Bundle) throws -> Data {
        // First try without subdirectory (SPM .process flattens Resources/)
        if let url = bundle.url(forResource: name, withExtension: "json") {
            return try Data(contentsOf: url)
        }
        // Fallback: try with explicit subdirectory (useful for custom test bundles)
        if let url = bundle.url(forResource: name, withExtension: "json", subdirectory: "definitions") {
            return try Data(contentsOf: url)
        }
        throw DefinitionLoaderError.fileNotFound("\(name).json")
    }
}
