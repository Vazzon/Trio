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

    init(parser: any MealParser, lookup: any NutritionLookup) {
        self.parser = parser
        self.lookup = lookup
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
            let items = try await parser.parse(input)
            guard !items.isEmpty else { throw MealParserError.invalidResponse }
            var built: [VoiceMealReviewRow] = []
            for item in items {
                try Task.checkCancellation()
                try Self.validate(item)
                let nutrition = try await lookup.nutrition(for: item)
                try Self.validate(nutrition)
                built.append(VoiceMealReviewRow(item: item, nutrition: nutrition, forceEstimate: input.isPhotoOnly))
            }
            guard mine == generation else { return }
            rows = built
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

    // MARK: - Validation (reject, never clamp)

    private static func validate(_ item: ParsedFoodItem) throws {
        guard item.gramsEstimate.isFinite, item.gramsEstimate > 0, item.gramsEstimate <= VoiceMeal.maxGramsPerItem else {
            throw MealParserError.implausible("amount of \(item.name)")
        }
    }

    private static func validate(_ nutrition: VoiceMealNutrition) throws {
        guard nutrition.per100g.isPlausible else { throw MealParserError.implausible("nutrition values") }
    }
}

extension Treatments.StateModel: VoiceMealFillTarget {}
