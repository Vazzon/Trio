import Foundation
import Observation

/// One line on the review screen. `name` and `grams` are user-editable (grams only through the model).
struct VoiceMealReviewRow: Identifiable, Equatable {
    /// Why a row survives a re-analysis exactly as it is.
    enum KeepReason: Equatable {
        /// The user changed it (grams or name).
        case edited
        /// Untouched, but the same food as an edited row or a removed food: re-analysis drops parser items for that
        /// food, so the row is carried over instead of silently disappearing.
        case carried
    }

    let id: UUID
    var name: String
    /// The name the parser gave, before any rename; what a removal is remembered by.
    let originalName: String
    /// The display name as parsed (name + brand); per-100 g macros were looked up for this food.
    let parsedName: String
    fileprivate(set) var kept: KeepReason?
    /// The user changed this row (grams or name).
    var isLocked: Bool { kept == .edited }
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
        parsedName = name
        originalName = item.name
        grams = item.gramsEstimate
        quantity = item.quantity
        unit = item.unit
        assumption = item.assumption
        confidence = item.confidence
        self.nutrition = nutrition
        parsedIsEstimate = item.isEstimate
    }

    var macros: VoiceMealMacros { nutrition.per100g.scaled(toGrams: grams) }
    /// A renamed row keeps the macros of the food it was parsed as (no re-lookup): this names that food.
    var macrosSourceName: String? { VoiceMealText.fold(name) == VoiceMealText.fold(parsedName) ? nil : parsedName }
    var isEstimate: Bool {
        forcedEstimate || parsedIsEstimate || nutrition.source == .llmEstimate || macrosSourceName != nil
    }

    /// Names a parser item is compared against: current and original.
    var matchNames: [String] { [name, originalName] }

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
    /// Original parsed names of rows the user removed; kept across re-analyses of this model (one per sheet).
    @ObservationIgnored private var removedNames: [String] = []
    /// The kept (edited or carried) rows at the start of the latest re-analysis, so a failed one does not forget them.
    @ObservationIgnored private var keptRows: [VoiceMealReviewRow] = []
    /// Names of parser items the latest re-analysis dropped as the same food as a kept row or a removed food.
    private(set) var skippedFromPhoto: [String] = []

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
        if phase == .ready { keptRows = Self.rowsToKeep(rows, removedNames: removedNames) }
        let kept = keptRows
        let removedNames = removedNames
        phase = .analysing
        rows = []
        skippedFromPhoto = []
        do {
            let parser = parser
            let lookup = lookup
            let limit = maxConcurrentLookups
            // Enforced in code, whatever the parser does with the hint: items for kept or removed foods are dropped.
            let keptNames = kept.flatMap(\.matchNames)
            let fetched = try await Self.withDeadline(deadline) {
                try await Self.fetch(
                    input, parser: parser, lookup: lookup, limit: limit,
                    exclude: { Self.isDropped($0, lockedNames: keptNames, removedNames: removedNames) },
                    allowEmpty: !keptNames.isEmpty || !removedNames.isEmpty
                )
            }
            guard mine == generation else { return }
            // Kept rows first, in their old order, verbatim (same identity, grams and nutrition); then new rows.
            rows = kept + fetched.analysed.map {
                VoiceMealReviewRow(item: $0.item, nutrition: $0.nutrition, forceEstimate: input.isPhotoOnly)
            }
            skippedFromPhoto = fetched.skipped
            phase = .ready
        } catch {
            guard mine == generation else { return }
            rows = []
            phase = error is CancellationError ? .idle : .failed(error.localizedDescription)
        }
    }

    func remove(_ id: VoiceMealReviewRow.ID) {
        guard let removed = rows.first(where: { $0.id == id }) else { return }
        if !removedNames.contains(removed.originalName) { removedNames.append(removed.originalName) }
        rows.removeAll { $0.id == id }
        // Rows are separate identities even when named alike: the survivors of a same-named removal are kept as they
        // are, so a re-analysis neither drops nor re-creates them.
        // `carried`, not `edited`: the user did not touch them, so they must not say "edited by you".
        for index in rows.indices where VoiceMealText.sameFood(rows[index].name, removed.name) && rows[index].kept != .edited {
            rows[index].kept = .carried
        }
    }

    /// The rows a re-analysis keeps verbatim: every edited row, plus every untouched row that is the same food as a
    /// kept row or a removed food (to a fixed point), because parser items for those foods are dropped. So no row on
    /// screen disappears unless the user removed it.
    nonisolated static func rowsToKeep(_ rows: [VoiceMealReviewRow], removedNames: [String]) -> [VoiceMealReviewRow] {
        var result = rows
        var anchors = removedNames + rows.filter { $0.kept != nil }.flatMap(\.matchNames)
        var changed = true
        while changed {
            changed = false
            for index in result.indices where result[index].kept == nil {
                let names = result[index].matchNames
                guard anchors.contains(where: { anchor in names.contains { VoiceMealText.sameFood($0, anchor) } })
                else { continue }
                result[index].kept = .carried
                anchors += names
                changed = true
            }
        }
        return result.filter { $0.kept != nil }
    }

    /// Input for adding a photo to the current meal: the original transcript plus what the user did to the rows,
    /// so edited amounts and removed foods survive the re-analysis.
    func inputAddingPhoto(_ jpeg: Data, transcript: String?) -> VoiceMealInput {
        VoiceMealInput(transcript: transcript, imageJPEG: jpeg, corrections: correctionsLine())
    }

    /// The hint for the parser: kept rows ("Already confirmed by the user, do not list again: Jajka 120 g; …")
    /// and removed foods ("Removed by the user: …"). Other untouched rows are not listed, so a photo may still refine
    /// them. nil when the user changed nothing. Only a hint: `analyse` enforces it in code.
    func correctionsLine() -> String? {
        let locked = phase == .ready ? Self.rowsToKeep(rows, removedNames: removedNames) : keptRows
        var lines: [String] = []
        if !locked.isEmpty {
            let list = locked
                .map { "\(VoiceMealText.hintName($0.name)) \(VoiceMealReviewRow.format($0.grams)) g" }
                .joined(separator: "; ")
            lines.append("Already confirmed by the user, do not list again: \(list)")
        }
        if !removedNames.isEmpty {
            lines.append("Removed by the user: \(removedNames.map(VoiceMealText.hintName).joined(separator: "; "))")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// True for a returned item that names a kept row (current or original name) or a removed food.
    nonisolated static func isDropped(_ item: ParsedFoodItem, lockedNames: [String], removedNames: [String]) -> Bool {
        (lockedNames + removedNames).contains { VoiceMealText.sameFood(item.name, $0) }
    }

    /// Accepts finite values in 0...maxGramsPerItem. Anything else is rejected and the previous value stays.
    @discardableResult func setGrams(_ grams: Double, for id: VoiceMealReviewRow.ID) -> Bool {
        guard grams.isFinite, (0 ... VoiceMeal.maxGramsPerItem).contains(grams),
              let index = rows.firstIndex(where: { $0.id == id }) else { return false }
        // Snap-backs and re-sets of the same value are not user edits.
        let old = rows[index].grams
        if abs(old - grams) < 0.01 || VoiceMealReviewRow.format(old) == VoiceMealReviewRow.format(grams) { return true }
        rows[index].grams = grams
        rows[index].kept = .edited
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
        guard rows[index].name != name else { return }
        rows[index].name = name
        rows[index].kept = .edited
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

    private struct Fetched: Sendable {
        let analysed: [Analysed]
        /// Names of the dropped items, once each (folded comparison), in parser order.
        let skipped: [String]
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
        limit: Int,
        exclude: @Sendable(ParsedFoodItem) -> Bool,
        allowEmpty: Bool
    ) async throws -> Fetched {
        let returned = try await parser.parse(input)
        // An empty answer is invalid on a first analysis; after user edits it may just mean "nothing new".
        guard !returned.isEmpty || allowEmpty else { throw MealParserError.invalidResponse }
        let items = returned.filter { !exclude($0) }
        var skipped: [String] = []
        for item in returned where exclude(item) {
            let name = VoiceMealText.hintName(item.name)
            if !skipped.contains(where: { VoiceMealText.fold($0) == VoiceMealText.fold(name) }) { skipped.append(name) }
        }
        guard !items.isEmpty else { return Fetched(analysed: [], skipped: skipped) }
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
        let analysed = try zip(items, found).map { item, nutrition in
            guard let nutrition else { throw MealParserError.invalidResponse }
            return Analysed(item: item, nutrition: nutrition)
        }
        return Fetched(analysed: analysed, skipped: skipped)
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
