import Foundation

/// Where the cache keeps its bytes. Injectable so tests never touch the disk.
protocol VoiceMealCacheStorage {
    func read() -> Data?
    func write(_ data: Data)
}

/// One small JSON file in Application Support: `VoiceMeal/nutrition-cache.json`.
struct VoiceMealFileCacheStorage: VoiceMealCacheStorage {
    let url: URL

    init(url: URL? = nil) {
        self.url = url ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VoiceMeal", isDirectory: true)
            .appendingPathComponent("nutrition-cache.json")
    }

    func read() -> Data? { try? Data(contentsOf: url) }

    func write(_ data: Data) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

/// Caches Open Food Facts hits only (never failures, never LLM guesses), 30 days.
actor VoiceMealNutritionCache {
    static let ttl: TimeInterval = 30 * 24 * 3600
    static let maxEntries = 500
    /// The app-wide instance: one file, one in-memory copy.
    static let shared = VoiceMealNutritionCache(storage: VoiceMealFileCacheStorage())

    private struct Entry: Codable {
        var carbs: Double
        var fat: Double
        var protein: Double
        var generic: Bool
        var storedAt: Date
    }

    private let storage: VoiceMealCacheStorage
    private let now: () -> Date
    private var entries: [String: Entry]?

    init(storage: VoiceMealCacheStorage, now: @escaping () -> Date = Date.init) {
        self.storage = storage
        self.now = now
    }

    static func key(for item: ParsedFoodItem) -> String {
        let brand = VoiceMealText.nonEmpty(item.brand).map(VoiceMealText.fold) ?? ""
        return VoiceMealText.fold(item.name) + "|" + brand
    }

    func hit(for item: ParsedFoodItem) -> VoiceMealNutrition? {
        let key = Self.key(for: item)
        guard let entry = load()[key] else { return nil }
        let macros = VoiceMealMacros(carbs: entry.carbs, fat: entry.fat, protein: entry.protein)
        guard now().timeIntervalSince(entry.storedAt) < Self.ttl, macros.isPlausible else {
            entries?[key] = nil
            persist()
            return nil
        }
        return VoiceMealNutrition(per100g: macros, source: entry.generic ? .offGeneric : .off)
    }

    func store(_ nutrition: VoiceMealNutrition, for item: ParsedFoodItem) {
        guard nutrition.source != .llmEstimate, nutrition.per100g.isPlausible else { return }
        var all = load()
        let m = nutrition.per100g
        all[Self.key(for: item)] = Entry(
            carbs: m.carbs, fat: m.fat, protein: m.protein,
            generic: nutrition.source == .offGeneric, storedAt: now()
        )
        if all.count > Self.maxEntries {
            for key in all.sorted(by: { $0.value.storedAt < $1.value.storedAt }).prefix(all.count - Self.maxEntries).map(\.key) {
                all[key] = nil
            }
        }
        entries = all
        persist()
    }

    private func load() -> [String: Entry] {
        if let entries { return entries }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let loaded = storage.read().flatMap { try? decoder.decode([String: Entry].self, from: $0) } ?? [:]
        entries = loaded
        return loaded
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        if let data = try? encoder.encode(entries ?? [:]) { storage.write(data) }
    }
}

/// cache → Open Food Facts → LLM estimate. An OFF failure or miss falls through to the LLM; an LLM failure throws.
struct VoiceMealNutritionLookupChain: NutritionLookup {
    let cache: VoiceMealNutritionCache
    let off: any VoiceMealOpenFoodFactsSearching
    let llm: any NutritionLookup

    func nutrition(for item: ParsedFoodItem) async throws -> VoiceMealNutrition {
        try Task.checkCancellation()
        if let cached = await cache.hit(for: item) { return cached }
        do {
            if let found = try await off.find(item) {
                await cache.store(found, for: item)
                return found
            }
        } catch {
            try Self.rethrowIfCancelled(error)
        }
        do {
            return try await llm.nutrition(for: item)
        } catch {
            try Self.rethrowIfCancelled(error)
            throw error
        }
    }

    /// A cancel during a network call ends as a cancellation (review goes idle), not as a failure message.
    private static func rethrowIfCancelled(_ error: Error) throws {
        if error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled {
            throw CancellationError()
        }
    }
}
