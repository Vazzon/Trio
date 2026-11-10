import Foundation

/// Open Food Facts search-a-licious (`search.openfoodfacts.org/search`): public, no key, plain GET over URLSession.
/// Chosen over `cgi/search.pl` after the 2026-11-10 probe (5/5 vs 3/5 answered, see the spec). Only a food name
/// (and brand) leaves the phone.
protocol VoiceMealOpenFoodFactsSearching {
    /// nil = no usable match. Throws on transport, HTTP or decode failure.
    func find(_ item: ParsedFoodItem) async throws -> VoiceMealNutrition?
}

enum VoiceMealOpenFoodFactsError: Error, Equatable {
    case http(status: Int)
    case invalidResponse
}

struct VoiceMealOpenFoodFactsLookup: VoiceMealOpenFoodFactsSearching {
    typealias Transport = (URLRequest) async throws -> (Data, URLResponse)

    static let endpoint = URL(string: "https://search.openfoodfacts.org/search")!
    static let userAgent = "Trio-VoiceMeal/1.0 (personal build)"
    static let attemptTimeout: TimeInterval = 6
    static let totalBudget: TimeInterval = 10
    static let pageSize = 5

    private let transport: Transport
    private let now: () -> Date
    private let sleep: (TimeInterval) async throws -> Void

    init(
        transport: @escaping Transport = { try await URLSession.shared.data(for: $0) },
        now: @escaping () -> Date = Date.init,
        sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.transport = transport
        self.now = now
        self.sleep = sleep
    }

    func find(_ item: ParsedFoodItem) async throws -> VoiceMealNutrition? {
        let brand = VoiceMealText.nonEmpty(item.brand)
        let start = now()
        var attempt = 0
        while true {
            attempt += 1
            let remaining = Self.totalBudget - now().timeIntervalSince(start)
            guard remaining > 0 else { throw URLError(.timedOut) }
            let request = Self.makeRequest(name: item.name, brand: brand, timeout: min(Self.attemptTimeout, remaining))
            do {
                let (data, response) = try await send(request, timeout: request.timeoutInterval)
                if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
                    throw VoiceMealOpenFoodFactsError.http(status: http.statusCode)
                }
                return try Self.match(Self.decode(data), item: item)
            } catch {
                try Task.checkCancellation()
                if (error as? URLError)?.code == .cancelled { throw CancellationError() }
                guard attempt < 2, Self.isRetryable(error) else { throw error }
            }
        }
    }

    /// Races the transport against a sleep, so the deadline holds even when the transport never answers.
    private func send(_ request: URLRequest, timeout: TimeInterval) async throws -> (Data, URLResponse) {
        try await withThrowingTaskGroup(of: (Data, URLResponse)?.self) { group in
            group.addTask { try await transport(request) }
            group.addTask {
                try await sleep(timeout)
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let answer = first else { throw URLError(.timedOut) }
            return answer
        }
    }

    // MARK: - Request

    static func makeRequest(name: String, brand: String?, timeout: TimeInterval) -> URLRequest {
        let query = [
            "q": [name, brand].compactMap { $0 }.joined(separator: " "),
            "page_size": String(pageSize),
            "fields": "product_name,brands,nutriments"
        ]
        // Encode by hand: URLComponents leaves '+' alone, which the server reads as a space.
        let encoded = query.sorted { $0.key < $1.key }
            .map { "\($0.key)=\(percentEncode($0.value))" }
            .joined(separator: "&")
        var request = URLRequest(url: URL(string: endpoint.absoluteString + "?" + encoded)!, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    static func percentEncode(_ text: String) -> String {
        // ASCII unreserved only (RFC 3986): `.alphanumerics` would let "ż" through unescaped.
        // The result is pure ASCII, so `URL(string:)` in makeRequest cannot fail.
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    static func isRetryable(_ error: Error) -> Bool {
        if case let VoiceMealOpenFoodFactsError.http(status) = error { return (500 ..< 600).contains(status) }
        if let urlError = error as? URLError { return urlError.code == .timedOut }
        return false
    }

    // MARK: - Response

    struct Hit {
        var name: String?
        var brands: [String]
        var per100g: VoiceMealMacros?
    }

    private struct LossyHit: Decodable {
        let hit: Hit

        private enum Keys: String, CodingKey { case product_name, brands, nutriments }
        private enum NutrientKeys: String, CodingKey {
            case carbs = "carbohydrates_100g"
            case fat = "fat_100g"
            case protein = "proteins_100g"
        }

        /// A number, or a numeric string with a dot decimal separator ("1,5" is not accepted).
        private static func number(_ container: KeyedDecodingContainer<NutrientKeys>, _ key: NutrientKeys) -> Double? {
            if let value = try? container.decode(Double.self, forKey: key) { return value }
            guard let text = try? container.decode(String.self, forKey: key),
                  !text.isEmpty, text.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }) else { return nil }
            return Double(text)
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            var brands: [String] = []
            if let list = try? container.decode([String].self, forKey: .brands) {
                brands = list
            } else if let text = try? container.decode(String.self, forKey: .brands) {
                brands = text.split(separator: ",").map(String.init)
            }
            var macros: VoiceMealMacros?
            if let n = try? container.nestedContainer(keyedBy: NutrientKeys.self, forKey: .nutriments),
               let carbs = Self.number(n, .carbs), let fat = Self.number(n, .fat), let protein = Self.number(n, .protein)
            {
                macros = VoiceMealMacros(carbs: carbs, fat: fat, protein: protein)
            }
            hit = Hit(name: try? container.decode(String.self, forKey: .product_name), brands: brands, per100g: macros)
        }
    }

    private struct Payload: Decodable { let hits: [LossyHit] }

    static func decode(_ data: Data) throws -> [Hit] {
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            throw VoiceMealOpenFoodFactsError.invalidResponse
        }
        return payload.hits.map(\.hit)
    }

    /// Every food-name token (>= 3 letters) must match a product-name token: equal, or an inflected form —
    /// both >= 5 letters, same first 4, lengths within 2 (jajka / jajko). Stops "jajka" matching a chocolate egg,
    /// "kawa" matching "kawałki" and "kasza" matching "kasztany".
    static func nameMatches(_ itemName: String, productName: String?) -> Bool {
        guard let productName else { return false }
        var wanted = VoiceMealText.tokens(itemName).filter { $0.count >= 3 }
        if wanted.isEmpty { wanted = VoiceMealText.tokens(itemName) }
        guard !wanted.isEmpty else { return false }
        let have = VoiceMealText.tokens(productName)
        return wanted.allSatisfy { token in
            have.contains { $0 == token || isInflection($0, token) }
        }
    }

    static func isInflection(_ a: String, _ b: String) -> Bool {
        a.count >= 5 && b.count >= 5 && abs(a.count - b.count) <= 2 && a.prefix(4) == b.prefix(4)
    }

    /// Whole tokens only: "Ola" does not match "Coca-Cola".
    static func brandMatches(_ brand: String, hitBrands: [String]) -> Bool {
        let wanted = VoiceMealText.tokens(brand)
        guard !wanted.isEmpty else { return false }
        return hitBrands.contains { Set(wanted).isSubset(of: Set(VoiceMealText.tokens($0))) }
    }

    /// Branded: first hit matching name and brand -> `.off`. Unbranded: up to 3 hits matching the name; when their
    /// carbs disagree (spread > 10 g, or > 2x with a spread > 3 g) there is no answer, else the per-macro median -> `.offGeneric`.
    /// Hits with a missing, implausible or all-zero macro set are skipped.
    static func match(_ hits: [Hit], item: ParsedFoodItem) -> VoiceMealNutrition? {
        let brand = VoiceMealText.nonEmpty(item.brand)
        var generic: [VoiceMealMacros] = []
        for hit in hits {
            guard let macros = hit.per100g, macros.isPlausible, macros.carbs + macros.fat + macros.protein > 0,
                  nameMatches(item.name, productName: hit.name) else { continue }
            if let brand {
                guard brandMatches(brand, hitBrands: hit.brands) else { continue }
                return VoiceMealNutrition(per100g: macros, source: .off)
            }
            generic.append(macros)
            if generic.count == 3 { break }
        }
        guard !generic.isEmpty else { return nil }
        let carbs = generic.map(\.carbs)
        if let low = carbs.min(), let high = carbs.max(), high - low > 10 || (high > 2 * low && high - low > 3) { return nil }
        let median = VoiceMealMacros(
            carbs: Self.median(carbs), fat: Self.median(generic.map(\.fat)), protein: Self.median(generic.map(\.protein))
        )
        guard median.isPlausible else { return nil }
        return VoiceMealNutrition(per100g: median, source: .offGeneric)
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
    }
}

enum VoiceMealText {
    /// The same food by name, in either direction, with the Open Food Facts inflection-aware rule
    /// (jajka / jajko, case and diacritics ignored).
    static func sameFood(_ a: String, _ b: String) -> Bool {
        VoiceMealOpenFoodFactsLookup.nameMatches(a, productName: b)
            || VoiceMealOpenFoodFactsLookup.nameMatches(b, productName: a)
    }

    /// A name for the parser hint: whitespace and newlines collapsed to single spaces, at most 60 characters.
    static func hintName(_ name: String) -> String {
        let collapsed = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(collapsed.prefix(60))
    }

    /// Lowercased, diacritic-folded (incl. ł), whitespace collapsed.
    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
            .replacingOccurrences(of: "ł", with: "l")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    /// Folded, split on anything that is not a letter or digit ("Coca-Cola" -> coca, cola).
    static func tokens(_ text: String) -> [String] {
        fold(text).split { !($0.isLetter || $0.isNumber) }.map(String.init)
    }

    static func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
