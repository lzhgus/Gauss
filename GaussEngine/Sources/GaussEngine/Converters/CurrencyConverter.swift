import Foundation

/// Converts between currencies using exchange rates relative to USD.
/// Ships with static fallback rates (major fiat + crypto); call `updateRates(_:)` or
/// `mergeRates(_:)` to supply live rates.
public final class CurrencyConverter {
    private let lock = NSLock()
    private var _rates: [String: Double]

    /// Map from currency code (e.g., "USD") to rate relative to USD.
    public var rates: [String: Double] {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _rates
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _rates = newValue
        }
    }

    public init() {
        // Static fallback rates (units per 1 USD) for offline use and testing
        _rates = [
            "USD": 1.0,
            "EUR": 0.92,
            "GBP": 0.79,
            "JPY": 149.5,
            "CNY": 7.29,
            "AUD": 1.53,
            "CAD": 1.36,
            "CHF": 0.88,
            "HKD": 7.82,
            "SGD": 1.34,
            "KRW": 1320.0,
            "TWD": 31.5,
            "INR": 83.1,
            "BRL": 4.97,
            "MXN": 17.15,
            // Static crypto fallback rates (coins per 1 USD)
            "BTC": 1.0 / 48000.0,
            "ETH": 1.0 / 1550.0,
            "SOL": 1.0 / 59.0,
            "USDT": 1.0,
            "USDC": 1.0,
            "BNB": 1.0 / 460.0,
            "XRP": 1.0 / 0.78,
            "DOGE": 1.0 / 0.047,
            "ADA": 1.0 / 0.12,
            "TON": 1.0 / 0.7,
            "XNO": 1.0 / 0.21,
        ]
    }

    /// Convert an amount from one currency to another.
    /// Returns nil if either currency code is unknown.
    public func convert(_ amount: Double, from: String, to: String) -> Double? {
        lock.lock()
        let fromRate = _rates[from]
        let toRate = _rates[to]
        lock.unlock()
        guard let fromRate = fromRate, let toRate = toRate, fromRate > 0 else { return nil }
        return amount / fromRate * toRate
    }

    /// Replace all rates with new values.
    public func updateRates(_ newRates: [String: Double]) {
        lock.lock()
        _rates = newRates
        lock.unlock()
    }

    /// Merge additional or updated rates into the existing rate table without
    /// discarding unrelated entries (e.g., merging live crypto rates alongside fiat rates).
    public func mergeRates(_ additionalRates: [String: Double]) {
        lock.lock()
        for (code, rate) in additionalRates where rate > 0 {
            _rates[code] = rate
        }
        lock.unlock()
    }
}
