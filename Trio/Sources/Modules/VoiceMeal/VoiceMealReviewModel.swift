import Foundation
import Observation

/// One line on the review screen. `name` and `grams` are user-editable (grams only through the model).
struct VoiceMealReviewRow: Identifiable, Equatable {
    let id: UUID
    var name: String
    fileprivate(set) var grams: Double
    /// What the user said, e.g. 2 + "sztuki".
    let quantity: Double
    let unit: String
    let assumption: String?
    let confidence: Double
    let nutrition: VoiceMealNutrition
    private let parsedIsEstimate: Bool

    /// Photo-only meals: no amount was spoken, so the row is an estimate whatever the model says.
    private let forcedEstimate: Bool

    init(id: UUID = UUID(), item: ParsedFoodItem, nutrition: VoiceMealNutrition, forceEstimate: Bool = false) {
        forcedEstimate = forceEstimate
        self.id = id
        name = [item.name, item.brand].compactMap { $0 }.joined(separator: " ")
        grams = item.gramsEstimate
        quantity = item.quantity
        unit = item.unit
        assumption = item.assumption
        confidence = item.confidence
        self.nutrition = nutrition
        parsedIsEstimate = item.isEstimate
    }

    var macros: VoiceMealMacros { nutrition.per100g.scaled(toGrams: grams) }
    var isEstimate: Bool { forcedEstimate || parsedIsEstimate || nutrition.source == .llmEstimate }

    /// "2 sztuki"
    var spokenEcho: String { "\(Self.format(quantity)) \(unit)" }

    /// "Jajka 2 sztuki (100 g)"
    var noteEntry: String { "\(name) \(spokenEcho) (\(Self.wholeString(grams)) g)" }

    /// Rounded to whole grams for display; never traps on NaN, infinity or huge values.
    static func wholeString(_ value: Double) -> String {
        guard let whole = VoiceMealReviewModel.wholeNumber(value) else { return "–" }
        return String(whole)
    }

    static func format(_ value: Double) -> String {
        guard value.isFinite else { return "–" }
        if let whole = VoiceMealReviewModel.wholeNumber(value), Double(whole) == value { return String(whole) }
        return String(format: "%g", value)
    }
}

/// The meal entry fields the review fills. `Treatments.StateModel` conforms.
protocol VoiceMealFillTarget: AnyObject {
    var carbs: Decimal { get set }
    var fat: Decimal { get set }
    var protein: Decimal { get set }
    var note: String { get set }
}

enum VoiceMealReviewPhase: Equatable {
    case idle
    case analysing
    case ready
    case failed(String)
}

@MainActor @Observable final class VoiceMealReviewModel {
    private(set) var phase: VoiceMealReviewPhase = .idle
    private(set) var rows: [VoiceMealReviewRow] = []

    @ObservationIgnored private let parser: any MealParser
    @ObservationIgnored private let lookup: any NutritionLookup
    /// Bumped on every `analyse`; an older call that finishes late must not overwrite a newer one.
    @ObservationIgnored private var generation = 0
    /// The input of the latest `analyse`: the transcript a photo is added to, and whether a photo was used.
    private(set) var input: VoiceMealInput?

    /// One overall limit for `analyse`, parser included, counted from its start.
    static let defaultDeadline: Duration = .seconds(45)
    static let defaultMaxConcurrentLookups = 4

    @ObservationIgnored private let deadline: Duration
    @ObservationIgnored private let maxConcurrentLookups: Int

    init(
        parser: any MealParser,
        lookup: any NutritionLookup,
        deadline: Duration = VoiceMealReviewModel.defaultDeadline,
        maxConcurrentLookups: Int = VoiceMealReviewModel.defaultMaxConcurrentLookups
    ) {
        self.parser = parser
        self.lookup = lookup
        self.deadline = deadline
        self.maxConcurrentLookups = max(1, maxConcurrentLookups)
    }

    var totals: VoiceMealMacros { rows.reduce(.zero) { $0 + $1.macros } }
    var containsEstimates: Bool { rows.contains { $0.isEstimate } }
    /// Ready, and at least one row would reach the note (0 g rows are left out).
    var canUse: Bool { phase == .ready && rows.contains { $0.grams > 0 } }

    var usesPhoto: Bool { input?.imageJPEG != nil }
    var isPhotoOnly: Bool { input?.isPhotoOnly ?? false }
    /// A photo boosts a spoken meal (needs a transcript) or replaces the photo of a photo-only meal,
    /// and needs a finished (ready or failed) analysis.
    var canAddPhoto: Bool {
        guard let input, !input.isEmpty else { return false }
        switch phase {
        case .failed,
             .ready: return true
        case .analysing,
             .idle: return false
        }
    }

    /// Parser, then one lookup per item. Any error or implausible value leaves no rows at all, never a partial list.
    func analyse(_ input: VoiceMealInput) async {
        generation += 1
        let mine = generation
        self.input = input
        phase = .analysing
        rows = []
        do {
            let parser = parser
            let lookup = lookup
            let limit = maxConcurrentLookups
            let analysed = try await Self.withDeadline(deadline) {
                try await Self.fetch(input, parser: parser, lookup: lookup, limit: limit)
            }
            guard mine == generation else { return }
            rows = analysed.map {
                VoiceMealReviewRow(item: $0.item, nutrition: $0.nutrition, forceEstimate: input.isPhotoOnly)
            }
            phase = .ready
        } catch {
            guard mine == generation else { return }
            rows = []
            phase = error is CancellationError ? .idle : .failed(error.localizedDescription)
        }
    }

    func remove(_ id: VoiceMealReviewRow.ID) {
        rows.removeAll { $0.id == id }
    }

    /// Accepts finite values in 0...maxGramsPerItem. Anything else is rejected and the previous value stays.
    @discardableResult func setGrams(_ grams: Double, for id: VoiceMealReviewRow.ID) -> Bool {
        guard grams.isFinite, (0 ... VoiceMeal.maxGramsPerItem).contains(grams),
              let index = rows.firstIndex(where: { $0.id == id }) else { return false }
        rows[index].grams = grams
        return true
    }

    /// Text from the grams field: empty means 0 g; "," or "." as decimal separator.
    @discardableResult func setGrams(text: String, for id: VoiceMealReviewRow.ID) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return setGrams(0, for: id) }
        guard let value = Double(trimmed.replacingOccurrences(of: ",", with: ".")) else { return false }
        return setGrams(value, for: id)
    }

    func setName(_ name: String, for id: VoiceMealReviewRow.ID) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[index].name = name
    }

    /// Replaces carbs/fat/protein with the totals rounded to whole grams and sets the note.
    /// The meal fields take whole grams; standard rounding (.5 up), so a non-zero total under 0.5 g becomes 0.
    /// Rows with 0 g stay out of the note. Returns false and touches nothing when not ready, nothing is left to
    /// use, or a total cannot be represented. Touches nothing else.
    @discardableResult func use(on target: VoiceMealFillTarget) -> Bool {
        guard canUse else { return false }
        let totals = totals
        guard let carbs = Self.wholeGrams(totals.carbs),
              let fat = Self.wholeGrams(totals.fat),
              let protein = Self.wholeGrams(totals.protein) else { return false }
        let list = rows.filter { $0.grams > 0 }.map(\.noteEntry).joined(separator: ", ")
        target.carbs = carbs
        target.fat = fat
        target.protein = protein
        let tag = isPhotoOnly ? Self.photoOnlyTag : (usesPhoto ? Self.photoTag : "")
        let tagged = "\(list)\(tag)"
        target.note = target.note.isEmpty ? tagged : "\(target.note) · \(tagged)"
        return true
    }

    /// Marks photo-assisted entries so the validation week can tell them from voice-only ones.
    nonisolated static let photoTag = " · foto"
    nonisolated static let photoOnlyTag = " · tylko foto"

    /// nil for NaN, infinity or values too large to be grams.
    nonisolated static func wholeGrams(_ value: Double) -> Decimal? {
        wholeNumber(value).map { Decimal($0) }
    }

    nonisolated static func wholeNumber(_ value: Double) -> Int? {
        guard value.isFinite, abs(value) < 1_000_000_000 else { return nil }
        return Int(value.rounded())
    }

    // MARK: - Analysis (parser, then bounded concurrent lookups, all under one deadline)

    private struct Analysed: Sendable {
        let item: ParsedFoodItem
        let nutrition: VoiceMealNutrition
    }

    /// Runs `work` against a timer. The loser is cancelled; a late timer throws `.timedOut`.
    /// Work that ignores cancellation would delay the throw, so fakes and clients must honour it.
    private nonisolated static func withDeadline<T: Sendable>(
        _ deadline: Duration,
        _ work: @escaping @Sendable() async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask {
                try await Task.sleep(for: deadline)
                return nil
            }
            group.addTask { try await work() }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            guard let value = first else { throw MealParserError.timedOut }
            return value
        }
    }

    /// Parser, then at most `limit` lookups at once. Result order is the parser's item order.
    private nonisolated static func fetch(
        _ input: VoiceMealInput,
        parser: any MealParser,
        lookup: any NutritionLookup,
        limit: Int
    ) async throws -> [Analysed] {
        let items = try await parser.parse(input)
        guard !items.isEmpty else { throw MealParserError.invalidResponse }
        for item in items {
            try Task.checkCancellation()
            try validate(item)
        }
        var found = [VoiceMealNutrition?](repeating: nil, count: items.count)
        try await withThrowingTaskGroup(of: (Int, VoiceMealNutrition).self) { group in
            var pending = items.indices.makeIterator()
            func startNext() {
                guard let index = pending.next() else { return }
                let item = items[index]
                group.addTask { (index, try await lookup.nutrition(for: item)) }
            }
            for _ in 0 ..< min(limit, items.count) { startNext() }
            while let (index, nutrition) = try await group.next() {
                try validate(nutrition)
                found[index] = nutrition
                try Task.checkCancellation()
                startNext()
            }
        }
        return try zip(items, found).map { item, nutrition in
            guard let nutrition else { throw MealParserError.invalidResponse }
            return Analysed(item: item, nutrition: nutrition)
        }
    }

    // MARK: - Validation (reject, never clamp)

    private nonisolated static func validate(_ item: ParsedFoodItem) throws {
        guard item.gramsEstimate.isFinite, item.gramsEstimate > 0, item.gramsEstimate <= VoiceMeal.maxGramsPerItem else {
            throw MealParserError.implausible("amount of \(item.name)")
        }
    }

    private nonisolated static func validate(_ nutrition: VoiceMealNutrition) throws {
        guard nutrition.per100g.isPlausible else { throw MealParserError.implausible("nutrition values") }
    }
}

extension Treatments.StateModel: VoiceMealFillTarget {}
