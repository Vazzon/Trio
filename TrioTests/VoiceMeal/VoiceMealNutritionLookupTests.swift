import Foundation
import Testing

@testable import Trio

/// Scripted transport: answers from a queue (last entry repeats), records every request.
final class ScriptedTransport: @unchecked Sendable {
    enum Reply {
        case data(Data, status: Int)
        case fail(Error)
    }

    private let lock = NSLock()
    private var replies: [Reply]
    private(set) var requests: [URLRequest] = []

    init(_ replies: [Reply]) { self.replies = replies }

    var calls: Int { lock.withLock { requests.count } }

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let reply: Reply = lock.withLock {
            requests.append(request)
            return replies.count > 1 ? replies.removeFirst() : replies[0]
        }
        switch reply {
        case let .data(data, status):
            return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        case let .fail(error):
            throw error
        }
    }
}

final class MemoryCacheStorage: VoiceMealCacheStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    func read() -> Data? { lock.withLock { data } }
    func write(_ data: Data) { lock.withLock { self.data = data } }
}

/// Never answers (until cancelled) and records each attempt's timeout.
final class HangingTransport: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [TimeInterval] = []
    var timeouts: [TimeInterval] { lock.withLock { seen } }

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        lock.withLock { seen.append(request.timeoutInterval) }
        try await Task.sleep(for: .seconds(3600))
        throw URLError(.badServerResponse)
    }
}

final class ClockBox: @unchecked Sendable {
    var date = Date(timeIntervalSince1970: 1_800_000_000)
}

enum LookupFixtures {
    static func item(_ name: String, brand: String? = nil) -> ParsedFoodItem {
        ReviewFixtures.item(name, brand: brand)
    }

    static func offBody(_ hits: [[String: Any]]) -> Data {
        try! JSONSerialization.data(withJSONObject: ["hits": hits])
    }

    /// Matches every food name used in these tests.
    static let anyFood = "Majonez ser jajka dżem"

    static func hit(
        name: String? = anyFood,
        brands: [String]? = nil,
        carbs: Any? = 1.0,
        fat: Any? = 2.0,
        protein: Any? = 3.0
    ) -> [String: Any] {
        var h: [String: Any] = [:]
        if let name { h["product_name"] = name }
        if let brands { h["brands"] = brands }
        var n: [String: Any] = ["energy-kcal_100g": 100]
        if let carbs { n["carbohydrates_100g"] = carbs }
        if let fat { n["fat_100g"] = fat }
        if let protein { n["proteins_100g"] = protein }
        h["nutriments"] = n
        return h
    }

    static func off(_ transport: ScriptedTransport) -> VoiceMealOpenFoodFactsLookup {
        VoiceMealOpenFoodFactsLookup(transport: transport.send)
    }

    static func found(_ hits: [[String: Any]], _ item: ParsedFoodItem) async throws -> VoiceMealNutrition? {
        try await off(ScriptedTransport([.data(offBody(hits), status: 200)])).find(item)
    }

    static func llmBody(_ content: String) -> Data {
        let body: [String: Any] = ["choices": [["message": ["content": content, "refusal": NSNull()], "finish_reason": "stop"]]]
        return try! JSONSerialization.data(withJSONObject: body)
    }

    static func llm(_ transport: ScriptedTransport) -> VoiceMealOpenAINutritionEstimator {
        VoiceMealOpenAINutritionEstimator(apiKey: "sk-test-not-a-real-key", transport: transport.send)
    }

    static let llmOK = llmBody(#"{"carbs_100g":5,"fat_100g":6,"protein_100g":7}"#)

    static func chain(
        off: ScriptedTransport,
        llm: ScriptedTransport,
        storage: MemoryCacheStorage = MemoryCacheStorage(),
        clock: ClockBox = ClockBox()
    ) -> VoiceMealNutritionLookupChain {
        VoiceMealNutritionLookupChain(
            cache: VoiceMealNutritionCache(storage: storage, now: { clock.date }),
            off: Self.off(off),
            llm: Self.llm(llm)
        )
    }
}

@Suite("Open Food Facts lookup") struct VoiceMealOpenFoodFactsLookupTests {
    @Test("Branded item: first hit whose brands contain the brand (diacritic/case-insensitive) is .off") func brandedMatch() async throws {
        let body = LookupFixtures.offBody([
            LookupFixtures.hit(brands: ["Hellmann's"], carbs: 9, fat: 9, protein: 9),
            LookupFixtures.hit(brands: ["Winiary", "Nestlé"], carbs: 2, fat: 70, protein: 1)
        ])
        let t = ScriptedTransport([.data(body, status: 200)])
        let result = try await LookupFixtures.off(t).find(LookupFixtures.item("Majonez", brand: "WINIARY"))
        #expect(result == VoiceMealNutrition(per100g: VoiceMealMacros(carbs: 2, fat: 70, protein: 1), source: .off))
    }

    @Test("Diacritics fold on both sides") func diacritics() async throws {
        let body = LookupFixtures.offBody([LookupFixtures.hit(brands: ["Łowicz"])])
        let t = ScriptedTransport([.data(body, status: 200)])
        let result = try await LookupFixtures.off(t).find(LookupFixtures.item("Dżem", brand: "lowicz"))
        #expect(result?.source == .off)
    }

    @Test("Unbranded item: first valid hit is .offGeneric") func unbranded() async throws {
        let body = LookupFixtures.offBody([LookupFixtures.hit(brands: ["X"], carbs: 4, fat: 5, protein: 6)])
        let t = ScriptedTransport([.data(body, status: 200)])
        let result = try await LookupFixtures.off(t).find(LookupFixtures.item("Jajka"))
        #expect(result == VoiceMealNutrition(per100g: VoiceMealMacros(carbs: 4, fat: 5, protein: 6), source: .offGeneric))
    }

    @Test("Brand mismatch: no match") func brandMismatch() async throws {
        let body = LookupFixtures.offBody([LookupFixtures.hit(brands: ["Kielecki"]), LookupFixtures.hit()])
        let t = ScriptedTransport([.data(body, status: 200)])
        #expect(try await LookupFixtures.off(t).find(LookupFixtures.item("Majonez", brand: "Winiary")) == nil)
    }

    @Test("Hits with a missing macro are skipped") func missingNutriments() async throws {
        var noNutriments = LookupFixtures.hit()
        noNutriments["nutriments"] = nil
        let body = LookupFixtures.offBody([
            noNutriments,
            LookupFixtures.hit(carbs: nil),
            LookupFixtures.hit(fat: nil),
            LookupFixtures.hit(protein: nil),
            LookupFixtures.hit(carbs: 7, fat: 8, protein: 9)
        ])
        let t = ScriptedTransport([.data(body, status: 200)])
        let result = try await LookupFixtures.off(t).find(LookupFixtures.item("Ser"))
        #expect(result?.per100g == VoiceMealMacros(carbs: 7, fat: 8, protein: 9))
    }

    @Test("Implausible OFF values are skipped, never clamped") func implausible() async throws {
        let body = LookupFixtures.offBody([
            LookupFixtures.hit(carbs: 250, fat: 0, protein: 0),
            LookupFixtures.hit(carbs: -1, fat: 0, protein: 0),
            LookupFixtures.hit(carbs: 60, fat: 60, protein: 60),
            LookupFixtures.hit(carbs: 10, fat: 10, protein: 10)
        ])
        let t = ScriptedTransport([.data(body, status: 200)])
        let result = try await LookupFixtures.off(t).find(LookupFixtures.item("Ser"))
        #expect(result?.per100g == VoiceMealMacros(carbs: 10, fat: 10, protein: 10))
    }

    @Test("503 then 200: retried once") func retryThenOK() async throws {
        let ok = LookupFixtures.offBody([LookupFixtures.hit()])
        let t = ScriptedTransport([.data(Data("<html>".utf8), status: 503), .data(ok, status: 200)])
        let result = try await LookupFixtures.off(t).find(LookupFixtures.item("Ser"))
        #expect(result != nil)
        #expect(t.calls == 2)
    }

    @Test("Timeout then 200: retried once") func timeoutRetry() async throws {
        let ok = LookupFixtures.offBody([LookupFixtures.hit()])
        let t = ScriptedTransport([.fail(URLError(.timedOut)), .data(ok, status: 200)])
        #expect(try await LookupFixtures.off(t).find(LookupFixtures.item("Ser")) != nil)
        #expect(t.calls == 2)
    }

    @Test("503 twice: throws after exactly 2 calls") func failsTwice() async {
        let t = ScriptedTransport([.data(Data(), status: 503)])
        await #expect(throws: VoiceMealOpenFoodFactsError.http(status: 503)) {
            _ = try await LookupFixtures.off(t).find(LookupFixtures.item("Ser"))
        }
        #expect(t.calls == 2)
    }

    @Test("4xx and offline are not retried") func noRetry() async {
        let t4 = ScriptedTransport([.data(Data(), status: 404)])
        _ = try? await LookupFixtures.off(t4).find(LookupFixtures.item("Ser"))
        #expect(t4.calls == 1)
        let tOff = ScriptedTransport([.fail(URLError(.notConnectedToInternet))])
        _ = try? await LookupFixtures.off(tOff).find(LookupFixtures.item("Ser"))
        #expect(tOff.calls == 1)
    }

    @Test("Garbage body throws a decode error") func decodeError() async {
        let t = ScriptedTransport([.data(Data("nope".utf8), status: 200)])
        await #expect(throws: VoiceMealOpenFoodFactsError.invalidResponse) {
            _ = try await LookupFixtures.off(t).find(LookupFixtures.item("Ser"))
        }
    }

    @Test("Unrelated product names do not match: 'jajka' skips a chocolate Easter egg") func nameMustMatch() async throws {
        let result = try await LookupFixtures.found([
            LookupFixtures.hit(name: "Czekoladowe pisanki niespodzianka", carbs: 55, fat: 30, protein: 7),
            LookupFixtures.hit(name: "Jajka z wolnego wybiegu", carbs: 1, fat: 10, protein: 12)
        ], LookupFixtures.item("jajka"))
        #expect(result?.per100g == VoiceMealMacros(carbs: 1, fat: 10, protein: 12))
    }

    @Test("Inflection: shared 4-letter prefix matches, a different word does not") func inflection() {
        #expect(VoiceMealOpenFoodFactsLookup.nameMatches("jajka", productName: "Jajko kurze"))
        #expect(VoiceMealOpenFoodFactsLookup.nameMatches("ser żółty", productName: "Żółty ser Gouda"))
        #expect(!VoiceMealOpenFoodFactsLookup.nameMatches("ser żółty", productName: "Ser biały"))
        #expect(!VoiceMealOpenFoodFactsLookup.nameMatches("jajka", productName: nil))
        // Short stems need an exact token; an inflection needs >= 5 letters and lengths within 2.
        #expect(!VoiceMealOpenFoodFactsLookup.nameMatches("kawa", productName: "Kawałki ananasa"))
        #expect(!VoiceMealOpenFoodFactsLookup.nameMatches("kasza", productName: "Kasztany jadalne"))
        #expect(!VoiceMealOpenFoodFactsLookup.nameMatches("masło", productName: "Maślanka naturalna"))
        #expect(VoiceMealOpenFoodFactsLookup.nameMatches("kawa", productName: "Kawa mielona"))
        #expect(VoiceMealOpenFoodFactsLookup.nameMatches("chleb", productName: "Chleba kromka"))
    }

    @Test("Branded: brand matches but product_name is unrelated: no match") func brandedUnrelatedName() async throws {
        let result = try await LookupFixtures.found(
            [LookupFixtures.hit(name: "Ketchup łagodny", brands: ["Winiary"])],
            LookupFixtures.item("Majonez", brand: "Winiary")
        )
        #expect(result == nil)
    }

    @Test("Brand match is by whole token: 'Ola' does not match 'Coca-Cola'") func brandTokens() async throws {
        #expect(try await LookupFixtures.found(
            [LookupFixtures.hit(brands: ["Coca-Cola"])], LookupFixtures.item("Ser", brand: "Ola")
        ) == nil)
        #expect(try await LookupFixtures.found(
            [LookupFixtures.hit(brands: ["Coca-Cola"])], LookupFixtures.item("Ser", brand: "coca cola")
        )?.source == .off)
    }

    @Test("Unbranded: three agreeing hits give the per-macro median, .offGeneric") func median() async throws {
        let result = try await LookupFixtures.found([
            LookupFixtures.hit(carbs: 10, fat: 1, protein: 30),
            LookupFixtures.hit(carbs: 14, fat: 3, protein: 10),
            LookupFixtures.hit(carbs: 12, fat: 2, protein: 20),
            LookupFixtures.hit(carbs: 90, fat: 0, protein: 0)
        ], LookupFixtures.item("Ser"))
        #expect(result == VoiceMealNutrition(per100g: VoiceMealMacros(carbs: 12, fat: 2, protein: 20), source: .offGeneric))
    }

    @Test(
        "Unbranded carbs disagreement: spread > 10 g, or > 2x with spread > 3 g, gives no answer",
        arguments: [(60.0, 75.0, false), (5.0, 12.0, false), (1.0, 3.0, true), (20.0, 25.0, true)]
    ) func disagree(low: Double, high: Double, agrees: Bool) async throws {
        let result = try await LookupFixtures.found([
            LookupFixtures.hit(carbs: low, fat: 1.0, protein: 1.0),
            LookupFixtures.hit(carbs: high, fat: 1.0, protein: 1.0)
        ], LookupFixtures.item("Ser"))
        if agrees {
            #expect(result?.per100g.carbs == (low + high) / 2)
            #expect(result?.source == .offGeneric)
        } else {
            #expect(result == nil)
        }
    }

    @Test("All-zero OFF hits are skipped as incomplete") func allZero() async throws {
        let result = try await LookupFixtures.found([
            LookupFixtures.hit(carbs: 0.0, fat: 0.0, protein: 0.0),
            LookupFixtures.hit(carbs: 5.0, fat: 1.0, protein: 1.0)
        ], LookupFixtures.item("Ser"))
        #expect(result?.per100g.carbs == 5)
        #expect(
            try await LookupFixtures
                .found([LookupFixtures.hit(carbs: 0.0, fat: 0.0, protein: 0.0)], LookupFixtures.item("Ser")) == nil
        )
    }

    @Test("Numeric strings parse with a dot only") func numericStrings() async throws {
        let ok = try await LookupFixtures.found(
            [LookupFixtures.hit(carbs: "12.5", fat: "1", protein: "3.25")], LookupFixtures.item("Ser")
        )
        #expect(ok?.per100g == VoiceMealMacros(carbs: 12.5, fat: 1, protein: 3.25))
        #expect(try await LookupFixtures.found(
            [LookupFixtures.hit(carbs: "12,5", fat: "1", protein: "3")], LookupFixtures.item("Ser")
        ) == nil)
        #expect(try await LookupFixtures.found(
            [LookupFixtures.hit(carbs: "1e2", fat: "1", protein: "3")], LookupFixtures.item("Ser")
        ) == nil)
    }

    @Test("A transport that never answers throws within the budget, 6 s then the remaining 4 s") func deadline() async {
        let clock = ClockBox()
        let hang = HangingTransport()
        let lookup = VoiceMealOpenFoodFactsLookup(
            transport: hang.send,
            now: { clock.date },
            sleep: { clock.date.addTimeInterval($0) }
        )
        await #expect(throws: URLError.self) {
            _ = try await lookup.find(LookupFixtures.item("Ser"))
        }
        #expect(hang.timeouts == [6, 4])
    }

    @Test("The query is percent-encoded: spaces, diacritics and '+'") func encoding() throws {
        let zurek = VoiceMealOpenFoodFactsLookup.makeRequest(name: "żurek śmietana", brand: nil, timeout: 6)
        #expect(zurek.url!.absoluteString.contains("q=%C5%BCurek%20%C5%9Bmietana"))
        let plus = VoiceMealOpenFoodFactsLookup.makeRequest(name: "a+b", brand: "c&d", timeout: 6)
        let comps = try #require(URLComponents(url: plus.url!, resolvingAgainstBaseURL: false))
        #expect(plus.url!.absoluteString.contains("q=a%2Bb%20c%26d"))
        #expect(comps.queryItems?.first { $0.name == "q" }?.value == "a+b c&d")
    }

    @Test("Request carries only name and brand, a GET with the app User-Agent, 6 s timeout") func requestShape() async throws {
        let t = ScriptedTransport([.data(LookupFixtures.offBody([]), status: 200)])
        _ = try await LookupFixtures.off(t).find(LookupFixtures.item("Majonez", brand: "Winiary"))
        let request = try #require(t.requests.first)
        #expect(request.httpMethod == "GET")
        #expect(request.httpBody == nil)
        #expect(request.timeoutInterval == 6)
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "Trio-VoiceMeal/1.0 (personal build)")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        let comps = try #require(URLComponents(url: request.url!, resolvingAgainstBaseURL: false))
        #expect(comps.host == "search.openfoodfacts.org")
        let q = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(q["q"] == "Majonez Winiary")
        #expect(Set(q.keys) == ["q", "page_size", "fields"])
    }
}

@Suite("OpenAI nutrition estimator") struct VoiceMealOpenAINutritionEstimatorTests {
    @Test("Parses per-100 g values as .llmEstimate") func parses() async throws {
        let t = ScriptedTransport([.data(LookupFixtures.llmOK, status: 200)])
        let result = try await LookupFixtures.llm(t).nutrition(for: LookupFixtures.item("Pierogi"))
        #expect(result == VoiceMealNutrition(per100g: VoiceMealMacros(carbs: 5, fat: 6, protein: 7), source: .llmEstimate))
    }

    @Test("Implausible values are rejected, never clamped") func rejects() async {
        for content in [
            #"{"carbs_100g":150,"fat_100g":1,"protein_100g":1}"#,
            #"{"carbs_100g":-5,"fat_100g":1,"protein_100g":1}"#,
            #"{"carbs_100g":60,"fat_100g":60,"protein_100g":1}"#
        ] {
            let t = ScriptedTransport([.data(LookupFixtures.llmBody(content), status: 200)])
            await #expect(throws: MealParserError.implausible("nutrition values")) {
                _ = try await LookupFixtures.llm(t).nutrition(for: LookupFixtures.item("X"))
            }
        }
    }

    @Test("Bad shape, HTTP error and missing key throw") func failures() async {
        let bad = ScriptedTransport([.data(LookupFixtures.llmBody(#"{"carbs_100g":1}"#), status: 200)])
        await #expect(throws: MealParserError.invalidResponse) {
            _ = try await LookupFixtures.llm(bad).nutrition(for: LookupFixtures.item("X"))
        }
        let http = ScriptedTransport([.data(Data(), status: 500)])
        await #expect(throws: MealParserError.http(status: 500)) {
            _ = try await LookupFixtures.llm(http).nutrition(for: LookupFixtures.item("X"))
        }
        let noKey = VoiceMealOpenAINutritionEstimator(apiKey: nil, transport: ScriptedTransport([]).send)
        await #expect(throws: MealParserError.missingAPIKey) {
            _ = try await noKey.nutrition(for: LookupFixtures.item("X"))
        }
    }

    @Test("Request: model, strict schema, only name and brand in the prompt; key never in the body") func requestShape() throws {
        let key = "sk-test-not-a-real-key"
        let est = VoiceMealOpenAINutritionEstimator(apiKey: key, transport: ScriptedTransport([]).send)
        let item = ParsedFoodItem(
            name: "Majonez", brand: "Winiary", quantity: 3, unit: "łyżka", gramsEstimate: 45,
            confidence: 0.4, assumption: "SECRET-ASSUMPTION"
        )
        let request = try est.makeRequest(for: item)
        #expect(request.url == OpenAIMealParser.endpoint)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(key)")
        let raw = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        #expect(body["model"] as? String == OpenAIMealParser.model)
        let format = try #require(body["response_format"] as? [String: Any])
        #expect((format["json_schema"] as? [String: Any])?["strict"] as? Bool == true)
        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(messages.last?["content"] as? String == "Majonez Winiary")
        let text = String(decoding: raw, as: UTF8.self)
        #expect(!text.contains("SECRET-ASSUMPTION"))
        #expect(!text.contains("łyżka"))
        #expect(!text.contains(key))
    }
}

@Suite("Nutrition lookup chain and cache") struct VoiceMealNutritionLookupChainTests {
    static let offHit = LookupFixtures.offBody([LookupFixtures.hit(brands: ["Winiary"], carbs: 2, fat: 70, protein: 1)])

    @Test("OFF hit wins; LLM untouched") func offWins() async throws {
        let off = ScriptedTransport([.data(Self.offHit, status: 200)])
        let llm = ScriptedTransport([.data(LookupFixtures.llmOK, status: 200)])
        let result = try await LookupFixtures.chain(off: off, llm: llm)
            .nutrition(for: LookupFixtures.item("Majonez", brand: "Winiary"))
        #expect(result.source == .off)
        #expect(llm.calls == 0)
    }

    @Test("Brand mismatch falls through to the LLM") func mismatchToLLM() async throws {
        let off = ScriptedTransport([.data(LookupFixtures.offBody([LookupFixtures.hit(brands: ["Kielecki"])]), status: 200)])
        let llm = ScriptedTransport([.data(LookupFixtures.llmOK, status: 200)])
        let result = try await LookupFixtures.chain(off: off, llm: llm)
            .nutrition(for: LookupFixtures.item("Majonez", brand: "Winiary"))
        #expect(result.source == .llmEstimate)
        #expect(llm.calls == 1)
    }

    @Test("503 twice falls through to the LLM") func offDownToLLM() async throws {
        let off = ScriptedTransport([.data(Data(), status: 503)])
        let llm = ScriptedTransport([.data(LookupFixtures.llmOK, status: 200)])
        let result = try await LookupFixtures.chain(off: off, llm: llm).nutrition(for: LookupFixtures.item("Ser"))
        #expect(result.source == .llmEstimate)
        #expect(off.calls == 2)
    }

    @Test("503 then 200 stays on OFF") func retryStaysOff() async throws {
        let off = ScriptedTransport([.data(Data(), status: 503), .data(Self.offHit, status: 200)])
        let llm = ScriptedTransport([.data(LookupFixtures.llmOK, status: 200)])
        let result = try await LookupFixtures.chain(off: off, llm: llm).nutrition(for: LookupFixtures.item("Majonez"))
        #expect(result.source == .offGeneric)
        #expect(llm.calls == 0)
    }

    @Test("LLM failure after OFF miss throws") func llmFailureThrows() async {
        let off = ScriptedTransport([.data(Data(), status: 503)])
        let llm = ScriptedTransport([.data(Data(), status: 500)])
        await #expect(throws: MealParserError.http(status: 500)) {
            _ = try await LookupFixtures.chain(off: off, llm: llm).nutrition(for: LookupFixtures.item("Ser"))
        }
    }

    @Test("Cache hit: zero transport calls, also across instances sharing the file") func cacheHit() async throws {
        let storage = MemoryCacheStorage()
        let off = ScriptedTransport([.data(Self.offHit, status: 200)])
        let llm = ScriptedTransport([.data(LookupFixtures.llmOK, status: 200)])
        let first = try await LookupFixtures.chain(off: off, llm: llm, storage: storage)
            .nutrition(for: LookupFixtures.item("Majonez", brand: "Winiary"))
        #expect(off.calls == 1)

        // Same food, different spelling: normalized key.
        let again = try await LookupFixtures.chain(off: off, llm: llm, storage: storage)
            .nutrition(for: LookupFixtures.item("  MAJONEZ ", brand: "winiary"))
        #expect(again == first)
        #expect(off.calls == 1)
        #expect(llm.calls == 0)
    }

    @Test("Failures and LLM estimates are not cached") func notCached() async throws {
        let storage = MemoryCacheStorage()
        let off = ScriptedTransport([.data(Data(), status: 503)])
        let llm = ScriptedTransport([.data(LookupFixtures.llmOK, status: 200)])
        let chain = LookupFixtures.chain(off: off, llm: llm, storage: storage)
        _ = try await chain.nutrition(for: LookupFixtures.item("Ser"))
        _ = try await chain.nutrition(for: LookupFixtures.item("Ser"))
        #expect(llm.calls == 2)
        #expect(off.calls == 4)
        #expect(storage.read() == nil)
    }

    @Test("TTL: valid at 29 days, expired at 31 days") func ttl() async throws {
        let storage = MemoryCacheStorage()
        let clock = ClockBox()
        let off = ScriptedTransport([.data(Self.offHit, status: 200)])
        let llm = ScriptedTransport([.data(LookupFixtures.llmOK, status: 200)])
        let chain = LookupFixtures.chain(off: off, llm: llm, storage: storage, clock: clock)
        let item = LookupFixtures.item("Majonez", brand: "Winiary")
        _ = try await chain.nutrition(for: item)
        clock.date.addTimeInterval(29 * 24 * 3600)
        _ = try await chain.nutrition(for: item)
        #expect(off.calls == 1)
        clock.date.addTimeInterval(2 * 24 * 3600)
        _ = try await chain.nutrition(for: item)
        #expect(off.calls == 2)
    }

    @Test("A corrupted cache file is ignored") func corruptCache() async throws {
        let storage = MemoryCacheStorage()
        storage.write(Data("not json".utf8))
        let off = ScriptedTransport([.data(Self.offHit, status: 200)])
        let llm = ScriptedTransport([.data(LookupFixtures.llmOK, status: 200)])
        let result = try await LookupFixtures.chain(off: off, llm: llm, storage: storage)
            .nutrition(for: LookupFixtures.item("Majonez", brand: "Winiary"))
        #expect(result.source == .off)
    }

    @Test("Key folds case, diacritics, whitespace") func keyNormalization() {
        let a = VoiceMealNutritionCache.key(for: LookupFixtures.item("Żółty  Ser", brand: " Łowicz "))
        let b = VoiceMealNutritionCache.key(for: LookupFixtures.item("zolty ser", brand: "LOWICZ"))
        #expect(a == b)
        #expect(a != VoiceMealNutritionCache.key(for: LookupFixtures.item("zolty ser")))
    }

    @Test("URLError.cancelled from the LLM becomes a cancellation, and the review ends idle") @MainActor func cancelledLLM() async {
        let off = ScriptedTransport([.data(Data(), status: 503)])
        let llm = ScriptedTransport([.fail(URLError(.cancelled))])
        let chain = LookupFixtures.chain(off: off, llm: llm)
        await #expect(throws: CancellationError.self) {
            _ = try await chain.nutrition(for: LookupFixtures.item("Ser"))
        }
        let model = VoiceMealReviewModel(parser: FakeMealParser(result: .success([ReviewFixtures.item("Ser")])), lookup: chain)
        await model.analyse(VoiceMealInput(transcript: "x"))
        #expect(model.phase == .idle)
        #expect(model.rows.isEmpty)
    }

    @Test("An all-zero LLM answer is accepted (black coffee, water)") func zeroLLM() async throws {
        let llm =
            ScriptedTransport([.data(LookupFixtures.llmBody(#"{"carbs_100g":0,"fat_100g":0,"protein_100g":0}"#), status: 200)])
        let result = try await LookupFixtures.llm(llm).nutrition(for: LookupFixtures.item("Woda"))
        #expect(result == VoiceMealNutrition(per100g: .zero, source: .llmEstimate))
    }

    @Test("makeNutritionLookup returns the chain") func factory() {
        #expect(VoiceMeal.makeNutritionLookup() is VoiceMealNutritionLookupChain)
    }
}

/// Counts calls; the first call ignores cancellation so the loop's own check has to stop the second.
final class CountingLookup: NutritionLookup, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var calls: Int { lock.withLock { count } }

    func nutrition(for _: ParsedFoodItem) async throws -> VoiceMealNutrition {
        lock.withLock { count += 1 }
        try? await Task.sleep(for: .milliseconds(200))
        return VoiceMealNutrition(per100g: VoiceMealMacros(carbs: 1, fat: 1, protein: 1), source: .off)
    }
}

@Suite("Review model cancellation") @MainActor struct VoiceMealReviewCancellationTests {
    @Test("A cancelled analyse stops calling the lookup and leaves no rows") func cancelled() async {
        let lookup = CountingLookup()
        let model = VoiceMealReviewModel(
            parser: FakeMealParser(result: .success([
                ReviewFixtures.item("A"),
                ReviewFixtures.item("B"),
                ReviewFixtures.item("C")
            ])),
            lookup: lookup,
            maxConcurrentLookups: 1 // one at a time: the cancel must stop the next from starting
        )
        let task = Task { await model.analyse(VoiceMealInput(transcript: "x")) }
        try? await Task.sleep(for: .milliseconds(60))
        task.cancel()
        await task.value
        #expect(lookup.calls == 1)
        #expect(model.rows.isEmpty)
        #expect(model.phase == .idle)
    }
}
