import Foundation

/// Offline time-zone lookup and conversion for global cities, IANA identifiers,
/// standard abbreviations, and `"local"`.
public struct TimeZoneConverter {

    public struct ResolvedTimeZone {
        public let timeZone: TimeZone
        public let label: String
    }

    // MARK: - City & Region Map (~100 entries → IANA TimeZone)

    private static let cityToIANA: [String: String] = [
        // Asia-Pacific
        "tokyo": "Asia/Tokyo",
        "osaka": "Asia/Tokyo",
        "kyoto": "Asia/Tokyo",
        "japan": "Asia/Tokyo",
        "beijing": "Asia/Shanghai",
        "shanghai": "Asia/Shanghai",
        "shenzhen": "Asia/Shanghai",
        "guangzhou": "Asia/Shanghai",
        "hangzhou": "Asia/Shanghai",
        "chengdu": "Asia/Shanghai",
        "china": "Asia/Shanghai",
        "hong kong": "Asia/Hong_Kong",
        "hongkong": "Asia/Hong_Kong",
        "hk": "Asia/Hong_Kong",
        "taipei": "Asia/Taipei",
        "taiwan": "Asia/Taipei",
        "singapore": "Asia/Singapore",
        "sg": "Asia/Singapore",
        "seoul": "Asia/Seoul",
        "korea": "Asia/Seoul",
        "sydney": "Australia/Sydney",
        "melbourne": "Australia/Melbourne",
        "brisbane": "Australia/Brisbane",
        "perth": "Australia/Perth",
        "auckland": "Pacific/Auckland",
        "mumbai": "Asia/Kolkata",
        "delhi": "Asia/Kolkata",
        "new delhi": "Asia/Kolkata",
        "bangalore": "Asia/Kolkata",
        "bengaluru": "Asia/Kolkata",
        "kolkata": "Asia/Kolkata",
        "india": "Asia/Kolkata",
        "bangkok": "Asia/Bangkok",
        "jakarta": "Asia/Jakarta",
        "manila": "Asia/Manila",
        "ho chi minh": "Asia/Ho_Chi_Minh",
        "saigon": "Asia/Ho_Chi_Minh",
        "hanoi": "Asia/Ho_Chi_Minh",
        "kuala lumpur": "Asia/Kuala_Lumpur",
        "kl": "Asia/Kuala_Lumpur",
        "dubai": "Asia/Dubai",
        "abu dhabi": "Asia/Dubai",
        "riyadh": "Asia/Riyadh",
        "doha": "Asia/Qatar",
        "tel aviv": "Asia/Jerusalem",
        "jerusalem": "Asia/Jerusalem",
        "istanbul": "Europe/Istanbul",
        "karachi": "Asia/Karachi",
        "dhaka": "Asia/Dhaka",
        "almaty": "Asia/Almaty",
        "kathmandu": "Asia/Kathmandu",

        // Europe
        "london": "Europe/London",
        "uk": "Europe/London",
        "dublin": "Europe/Dublin",
        "paris": "Europe/Paris",
        "berlin": "Europe/Berlin",
        "munich": "Europe/Berlin",
        "frankfurt": "Europe/Berlin",
        "amsterdam": "Europe/Amsterdam",
        "brussels": "Europe/Brussels",
        "zurich": "Europe/Zurich",
        "geneva": "Europe/Zurich",
        "madrid": "Europe/Madrid",
        "barcelona": "Europe/Madrid",
        "rome": "Europe/Rome",
        "milan": "Europe/Rome",
        "vienna": "Europe/Vienna",
        "stockholm": "Europe/Stockholm",
        "oslo": "Europe/Oslo",
        "copenhagen": "Europe/Copenhagen",
        "helsinki": "Europe/Helsinki",
        "warsaw": "Europe/Warsaw",
        "prague": "Europe/Prague",
        "budapest": "Europe/Budapest",
        "athens": "Europe/Athens",
        "lisbon": "Europe/Lisbon",
        "moscow": "Europe/Moscow",
        "kyiv": "Europe/Kyiv",
        "kiev": "Europe/Kyiv",
        "reykjavik": "Atlantic/Reykjavik",

        // Americas
        "new york": "America/New_York",
        "newyork": "America/New_York",
        "nyc": "America/New_York",
        "boston": "America/New_York",
        "miami": "America/New_York",
        "atlanta": "America/New_York",
        "washington": "America/New_York",
        "washington dc": "America/New_York",
        "philadelphia": "America/New_York",
        "detroit": "America/New_York",
        "chicago": "America/Chicago",
        "dallas": "America/Chicago",
        "houston": "America/Chicago",
        "austin": "America/Chicago",
        "minneapolis": "America/Chicago",
        "denver": "America/Denver",
        "phoenix": "America/Phoenix",
        "salt lake city": "America/Denver",
        "los angeles": "America/Los_Angeles",
        "losangeles": "America/Los_Angeles",
        "la": "America/Los_Angeles",
        "san francisco": "America/Los_Angeles",
        "sanfrancisco": "America/Los_Angeles",
        "sf": "America/Los_Angeles",
        "seattle": "America/Los_Angeles",
        "portland": "America/Los_Angeles",
        "san diego": "America/Los_Angeles",
        "las vegas": "America/Los_Angeles",
        "silicon valley": "America/Los_Angeles",
        "anchorage": "America/Anchorage",
        "alaska": "America/Anchorage",
        "honolulu": "Pacific/Honolulu",
        "hawaii": "Pacific/Honolulu",
        "toronto": "America/Toronto",
        "montreal": "America/Toronto",
        "ottawa": "America/Toronto",
        "vancouver": "America/Vancouver",
        "calgary": "America/Edmonton",
        "mexico city": "America/Mexico_City",
        "sao paulo": "America/Sao_Paulo",
        "são paulo": "America/Sao_Paulo",
        "rio de janeiro": "America/Sao_Paulo",
        "buenos aires": "America/Argentina/Buenos_Aires",
        "santiago": "America/Santiago",
        "bogota": "America/Bogota",
        "bogotá": "America/Bogota",
        "lima": "America/Lima",

        // Africa
        "cairo": "Africa/Cairo",
        "johannesburg": "Africa/Johannesburg",
        "cape town": "Africa/Johannesburg",
        "lagos": "Africa/Lagos",
        "nairobi": "Africa/Nairobi",
        "casablanca": "Africa/Casablanca",

        // Chinese city aliases
        "北京": "Asia/Shanghai",
        "上海": "Asia/Shanghai",
        "香港": "Asia/Hong_Kong",
        "台北": "Asia/Taipei",
        "东京": "Asia/Tokyo",
        "首尔": "Asia/Seoul",
        "新加坡": "Asia/Singapore",
        "悉尼": "Australia/Sydney",
        "伦敦": "Europe/London",
        "巴黎": "Europe/Paris",
        "柏林": "Europe/Berlin",
        "莫斯科": "Europe/Moscow",
        "迪拜": "Asia/Dubai",
        "纽约": "America/New_York",
        "洛杉矶": "America/Los_Angeles",
        "旧金山": "America/Los_Angeles",
        "芝加哥": "America/Chicago",
        "西雅图": "America/Los_Angeles",
        "多伦多": "America/Toronto",
    ]

    /// Fixed-offset abbreviations (seconds from GMT) for deterministic conversions year-round.
    private static let fixedAbbreviations: [String: (seconds: Int, label: String)] = [
        "UTC": (0, "UTC"),
        "GMT": (0, "GMT"),
        "ZULU": (0, "UTC"),
        "EST": (-5 * 3600, "EST"),
        "EDT": (-4 * 3600, "EDT"),
        "CST": (-6 * 3600, "CST"),
        "CDT": (-5 * 3600, "CDT"),
        "MST": (-7 * 3600, "MST"),
        "MDT": (-6 * 3600, "MDT"),
        "PST": (-8 * 3600, "PST"),
        "PDT": (-7 * 3600, "PDT"),
        "AKST": (-9 * 3600, "AKST"),
        "AKDT": (-8 * 3600, "AKDT"),
        "HST": (-10 * 3600, "HST"),
        "BST": (1 * 3600, "BST"),
        "WET": (0, "WET"),
        "WEST": (1 * 3600, "WEST"),
        "CET": (1 * 3600, "CET"),
        "CEST": (2 * 3600, "CEST"),
        "EET": (2 * 3600, "EET"),
        "EEST": (3 * 3600, "EEST"),
        "MSK": (3 * 3600, "MSK"),
        "GST": (4 * 3600, "GST"),
        "IST": (5 * 3600 + 1800, "IST"),
        "ICT": (7 * 3600, "ICT"),
        "SGT": (8 * 3600, "SGT"),
        "HKT": (8 * 3600, "HKT"),
        "AWST": (8 * 3600, "AWST"),
        "JST": (9 * 3600, "JST"),
        "KST": (9 * 3600, "KST"),
        "AEST": (10 * 3600, "AEST"),
        "AEDT": (11 * 3600, "AEDT"),
        "NZST": (12 * 3600, "NZST"),
        "NZDT": (13 * 3600, "NZDT"),
        "BRT": (-3 * 3600, "BRT"),
    ]

    /// Clean display abbreviations for cities whose Foundation `abbreviation(for:)` returns `GMT+8` etc.
    private static let ianaDisplayLabels: [String: String] = [
        "Asia/Tokyo": "JST",
        "Asia/Shanghai": "CST",
        "Asia/Hong_Kong": "HKT",
        "Asia/Taipei": "CST",
        "Asia/Singapore": "SGT",
        "Asia/Seoul": "KST",
        "Asia/Kolkata": "IST",
        "Asia/Dubai": "GST",
        "Asia/Bangkok": "ICT",
        "Europe/Moscow": "MSK",
    ]

    /// Thread-safe lock for DateFormatter usage.
    private static let formatterLock = NSLock()
    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "h:mm a"
        return df
    }()

    /// Regex for explicit clock-time timezone conversions, e.g.:
    /// - `8:30am EST in Beijing`
    /// - `14:00 UTC to PST`
    /// - `11 am PST to local`
    /// - `8:30am EST 换成 北京`
    private static let timeConversionRegex: NSRegularExpression = {
        let pattern = #"^(\d{1,2})(?::(\d{2}))?\s*(am|pm)?\s+([\p{L}][\p{L}0-9 _/+-]*?)\s+(?:in|to|as|换成|转成|转|等于多少)\s+([\p{L}][\p{L}0-9 _/+-]*)$"#
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    /// Regex for `time in <zone>` / `now in <zone>` / `现在` (case-insensitive) used for live refresh detection.
    private static let liveTimeRegex: NSRegularExpression = {
        let pattern = #"(?i)(?:\b(?:now|time\s+(?:in|to|as))\b|现在)"#
        return try! NSRegularExpression(pattern: pattern, options: [])
    }()

    public init() {}

    // MARK: - Lookup

    /// True if `phrase` matches a known multi-word or single-word city/region in the offline table.
    public static func isKnownLocation(_ phrase: String) -> Bool {
        let lower = phrase.trimmingCharacters(in: .whitespaces).lowercased()
        if lower == "local" || lower == "here" || lower == "本地" { return true }
        return cityToIANA[lower] != nil
    }

    /// Resolve a city name, timezone abbreviation, IANA identifier, or `"local"` / `"本地"`.
    public static func resolve(_ query: String, at date: Date = Date()) -> ResolvedTimeZone? {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        let upper = trimmed.uppercased()

        if lower == "local" || lower == "here" || lower == "本地" {
            let tz = TimeZone.current
            let label = tz.abbreviation(for: date) ?? "Local"
            return ResolvedTimeZone(timeZone: tz, label: label)
        }

        if let fixed = fixedAbbreviations[upper],
           let tz = TimeZone(secondsFromGMT: fixed.seconds) {
            return ResolvedTimeZone(timeZone: tz, label: fixed.label)
        }

        if let iana = cityToIANA[lower], let tz = TimeZone(identifier: iana) {
            let label = displayLabel(for: tz, iana: iana, at: date)
            return ResolvedTimeZone(timeZone: tz, label: label)
        }

        // Foundation abbreviation dictionary (e.g. "ART", "WAT", etc.)
        if let iana = TimeZone.abbreviationDictionary[upper],
           let tz = TimeZone(identifier: iana) {
            return ResolvedTimeZone(timeZone: tz, label: upper)
        }

        // Direct IANA identifier (e.g. "America/New_York")
        if trimmed.contains("/"), let tz = TimeZone(identifier: trimmed) {
            let label = displayLabel(for: tz, iana: trimmed, at: date)
            return ResolvedTimeZone(timeZone: tz, label: label)
        }

        return nil
    }

    private static func displayLabel(for tz: TimeZone, iana: String, at date: Date) -> String {
        if let preferred = ianaDisplayLabels[iana] {
            return preferred
        }
        return tz.abbreviation(for: date) ?? iana
    }

    // MARK: - Formatting & Conversion

    /// Format a `Date` in the target timezone (e.g. `"9:30 PM CST"`).
    public static func formatTime(_ date: Date, in target: String) -> String? {
        guard let resolved = resolve(target, at: date) else { return nil }
        return formatTime(date, resolved: resolved)
    }

    private static func formatTime(_ date: Date, resolved: ResolvedTimeZone) -> String {
        formatterLock.lock()
        timeFormatter.timeZone = resolved.timeZone
        let timeStr = timeFormatter.string(from: date)
        formatterLock.unlock()
        return "\(timeStr) \(resolved.label)"
    }

    /// Evaluates a clock-time timezone conversion expression such as:
    /// - `8:30am EST in Beijing`
    /// - `14:00 UTC to PST`
    /// - `11 am PST to local`
    /// Returns a formatted time string or nil if the input is not a time conversion.
    public static func evaluateTimeConversion(_ rawExpression: String, referenceDate: Date = Date()) -> String? {
        let trimmed = rawExpression.trimmingCharacters(in: .whitespaces)
        let ns = trimmed as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        guard let match = timeConversionRegex.firstMatch(in: trimmed, options: [], range: fullRange) else {
            return nil
        }

        let hourRange = match.range(at: 1)
        let minuteRange = match.range(at: 2)
        let ampmRange = match.range(at: 3)
        let fromRange = match.range(at: 4)
        let toRange = match.range(at: 5)

        // Require at least `:MM` or `am/pm` so numeric unit/currency conversions never match.
        let hasMinute = minuteRange.location != NSNotFound
        let hasAmPm = ampmRange.location != NSNotFound
        guard hasMinute || hasAmPm else { return nil }

        guard let rawHour = Int(ns.substring(with: hourRange)) else { return nil }
        let minute = hasMinute ? (Int(ns.substring(with: minuteRange)) ?? -1) : 0
        guard minute >= 0 && minute < 60 else { return nil }

        var hour = rawHour
        if hasAmPm {
            let ampm = ns.substring(with: ampmRange).lowercased()
            guard hour >= 1 && hour <= 12 else { return nil }
            if ampm == "am" {
                if hour == 12 { hour = 0 }
            } else if ampm == "pm" {
                if hour != 12 { hour += 12 }
            }
        } else {
            guard hour >= 0 && hour <= 23 else { return nil }
        }

        let fromStr = ns.substring(with: fromRange).trimmingCharacters(in: .whitespaces)
        let toStr = ns.substring(with: toRange).trimmingCharacters(in: .whitespaces)

        guard let fromTZ = resolve(fromStr, at: referenceDate),
              let toTZ = resolve(toStr, at: referenceDate) else {
            return nil
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = fromTZ.timeZone
        var comps = calendar.dateComponents([.year, .month, .day], from: referenceDate)
        comps.hour = hour
        comps.minute = minute
        comps.second = 0

        guard let sourceDate = calendar.date(from: comps) else { return nil }
        // Re-resolve target label at sourceDate for accurate DST abbreviation
        let targetResolved = resolve(toStr, at: sourceDate) ?? toTZ
        return formatTime(sourceDate, resolved: targetResolved)
    }

    /// Returns true if a document contains live time/timezone expressions that benefit
    /// from periodic 60-second refresh (e.g., `now`, `now in Tokyo`, `time in London`).
    public static func containsLiveTimeExpression(_ document: String) -> Bool {
        let ns = document as NSString
        guard ns.length > 0 else { return false }
        let range = NSRange(location: 0, length: ns.length)
        return liveTimeRegex.firstMatch(in: document, options: [], range: range) != nil
    }
}
