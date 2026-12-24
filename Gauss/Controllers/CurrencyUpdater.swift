import Foundation
import GaussEngine

final class CurrencyUpdater {
    private let currencyConverter: CurrencyConverter
    private var updateTimer: Timer?
    private let cacheFile: URL
    private let cryptoCacheFile: URL

    /// Called on the main thread after each rate refresh with a human-readable status string.
    var onRatesUpdated: ((String) -> Void)?

    /// The interval between periodic rate refreshes. Changing this reschedules the timer.
    var updateInterval: TimeInterval = 4 * 3600 {
        didSet {
            guard updateInterval != oldValue else { return }
            updateTimer?.invalidate()
            updateTimer = Timer.scheduledTimer(withTimeInterval: updateInterval, repeats: true) { [weak self] _ in
                self?.fetchRates()
            }
        }
    }

    private var lastUpdateDate: Date?

    private static let coinGeckoMap: [String: String] = [
        "bitcoin": "BTC",
        "ethereum": "ETH",
        "solana": "SOL",
        "tether": "USDT",
        "usd-coin": "USDC",
        "binancecoin": "BNB",
        "ripple": "XRP",
        "dogecoin": "DOGE",
        "cardano": "ADA",
        "the-open-network": "TON",
        "nano": "XNO",
    ]

    init(currencyConverter: CurrencyConverter) {
        self.currencyConverter = currencyConverter
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let gaussDir = appSupport.appendingPathComponent("Gauss")
        try? FileManager.default.createDirectory(at: gaussDir, withIntermediateDirectories: true)
        cacheFile = gaussDir.appendingPathComponent("rates.json")
        cryptoCacheFile = gaussDir.appendingPathComponent("crypto_rates.json")

        // Load cached rates first so currency & crypto conversion works offline
        loadCachedRates()
        loadCachedCryptoRates()

        // Fetch fresh rates immediately
        fetchRates()

        // Schedule periodic updates every 4 hours
        updateTimer = Timer.scheduledTimer(withTimeInterval: 4 * 3600, repeats: true) { [weak self] _ in
            self?.fetchRates()
        }
    }

    deinit {
        updateTimer?.invalidate()
    }

    func fetchRates() {
        fetchFiatRates()
        fetchCryptoRates()
    }

    private func fetchFiatRates() {
        // open.er-api.com covers ~160 currencies including RUB, which the ECB-based feeds lack.
        guard let url = URL(string: "https://open.er-api.com/v6/latest/USD") else { return }

        URLSession.shared.dataTask(with: url) { [weak self] data, _, error in
            guard let self = self, let data = data, error == nil else {
                DispatchQueue.main.async {
                    self?.onRatesUpdated?("Offline")
                }
                return
            }

            // Parse open.er-api.com response: {"result":"success","base_code":"USD","rates":{"EUR":0.92,...}}
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rates = json["rates"] as? [String: Double] else { return }

            var fullRates = rates
            fullRates["USD"] = 1.0

            // Merge into converter (thread-safe via NSLock) so live/fallback crypto rates stay intact
            self.currencyConverter.mergeRates(fullRates)

            // Cache to disk for offline use
            try? data.write(to: self.cacheFile)

            DispatchQueue.main.async {
                self.lastUpdateDate = Date()
                self.onRatesUpdated?("Updated just now")
            }
        }.resume()
    }

    /// Independently fetches free CoinGecko simple/price crypto rates.
    /// Silently ignores failures or rate-limiting (HTTP 429) without affecting fiat rates or status.
    private func fetchCryptoRates() {
        let ids = Self.coinGeckoMap.keys.sorted().joined(separator: ",")
        guard let url = URL(string: "https://api.coingecko.com/api/v3/simple/price?ids=\(ids)&vs_currencies=usd") else {
            return
        }

        URLSession.shared.dataTask(with: url) { [weak self] data, response, error in
            guard let self = self,
                  let data = data,
                  error == nil else { return }

            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return
            }

            guard let parsed = Self.parseCoinGeckoRates(data: data), !parsed.isEmpty else {
                return
            }

            self.currencyConverter.mergeRates(parsed)
            try? data.write(to: self.cryptoCacheFile)

            DispatchQueue.main.async {
                if self.lastUpdateDate != nil {
                    self.onRatesUpdated?(self.statusText())
                }
            }
        }.resume()
    }

    /// Parses CoinGecko `simple/price` JSON (`{"bitcoin":{"usd":90000}}`) into rate-per-1-USD entries.
    static func parseCoinGeckoRates(data: Data) -> [String: Double]? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Double]] else {
            return nil
        }
        var rates: [String: Double] = [:]
        for (coinId, code) in coinGeckoMap {
            if let usdPrice = json[coinId]?["usd"], usdPrice > 0 {
                rates[code] = 1.0 / usdPrice
            }
        }
        return rates
    }

    private func loadCachedRates() {
        guard let data = try? Data(contentsOf: cacheFile),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rates = json["rates"] as? [String: Double] else { return }

        var fullRates = rates
        fullRates["USD"] = 1.0
        currencyConverter.mergeRates(fullRates)
    }

    private func loadCachedCryptoRates() {
        guard let data = try? Data(contentsOf: cryptoCacheFile),
              let parsed = Self.parseCoinGeckoRates(data: data),
              !parsed.isEmpty else { return }
        currencyConverter.mergeRates(parsed)
    }

    func statusText() -> String {
        guard let date = lastUpdateDate else { return "Offline" }
        let minutes = Int(-date.timeIntervalSinceNow / 60)
        if minutes < 1 { return "Updated just now" }
        if minutes < 60 { return "Updated \(minutes)m ago" }
        let hours = minutes / 60
        return "Updated \(hours)h ago"
    }
}
