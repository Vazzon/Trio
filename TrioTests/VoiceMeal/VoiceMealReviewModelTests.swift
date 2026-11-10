import Foundation
import Testing

@testable import Trio

struct FakeMealParser: MealParser {
    var result: Result<[ParsedFoodItem], Error>
    func parse(_: VoiceMealInput) async throws -> [ParsedFoodItem] { try result.get() }
}

/// "slow" transcript answers late with item "Slow"; anything else answers at once with "Fast".
struct SlowThenFastParser: MealParser {
    func parse(_ input: VoiceMealInput) async throws -> [ParsedFoodItem] {
        if input.transcript == "slow" {
            try await Task.sleep(for: .milliseconds(300))
            return [ReviewFixtures.item("Slow")]
        }
        return [ReviewFixtures.item("Fast")]
    }
}

/// First call fails late, second call succeeds at once.
struct FailingSlowParser: MealParser {
    func parse(_ input: VoiceMealInput) async throws -> [ParsedFoodItem] {
        if input.transcript == "slow" {
            try await Task.sleep(for: .milliseconds(200))
            throw MealParserError.invalidResponse
        }
        return [ReviewFixtures.item("Fast")]
    }
}

/// Voice-only input succeeds; any input with a photo fails.
struct PhotoFailingParser: MealParser {
    func parse(_ input: VoiceMealInput) async throws -> [ParsedFoodItem] {
        if input.imageJPEG != nil { throw MealParserError.invalidResponse }
        return [ReviewFixtures.item("Voice")]
    }
}

/// Voice-only answers late with "Voice"; with a photo answers at once with "Photo".
struct SlowVoiceFastPhotoParser: MealParser {
    func parse(_ input: VoiceMealInput) async throws -> [ParsedFoodItem] {
        if input.imageJPEG != nil { return [ReviewFixtures.item("Photo")] }
        try await Task.sleep(for: .milliseconds(300))
        return [ReviewFixtures.item("Voice")]
    }
}

struct FakeNutritionLookup: NutritionLookup {
    var failingName: String?
    var source: VoiceMealMacroSource = .off
    var per100g = VoiceMealMacros(carbs: 10, fat: 20, protein: 30)
    struct Failure: Error {}
    func nutrition(for item: ParsedFoodItem) async throws -> VoiceMealNutrition {
        if item.name == failingName { throw Failure() }
        return VoiceMealNutrition(per100g: per100g, source: source)
    }
}

final class FakeFillTarget: VoiceMealFillTarget {
    var carbs: Decimal = 99
    var fat: Decimal = 99
    var protein: Decimal = 99
    var note: String = ""
}

enum ReviewFixtures {
    static func item(
        _ name: String,
        brand: String? = nil,
        quantity: Double = 1,
        unit: String = "szt",
        grams: Double = 100,
        confidence: Double = 0.95,
        assumption: String? = nil
    ) -> ParsedFoodItem {
        ParsedFoodItem(
            name: name,
            brand: brand,
            quantity: quantity,
            unit: unit,
            gramsEstimate: grams,
            confidence: confidence,
            assumption: assumption
        )
    }

    @MainActor static func model(
        _ items: [ParsedFoodItem],
        lookup: FakeNutritionLookup = FakeNutritionLookup()
    ) async -> VoiceMealReviewModel {
        let model = VoiceMealReviewModel(parser: FakeMealParser(result: .success(items)), lookup: lookup)
        await model.analyse(VoiceMealInput(transcript: "x"))
        return model
    }
}

@Suite("Voice meal review model") @MainActor struct VoiceMealReviewModelTests {
    @Test("Analyse builds one row per item with scaled macros and totals") func analyse() async {
        let model = await ReviewFixtures.model([
            ReviewFixtures.item("Jajka", quantity: 2, unit: "sztuki", grams: 100),
            ReviewFixtures.item("Majonez", brand: "Winiary", unit: "łyżka", grams: 50)
        ])
        #expect(model.phase == .ready)
        #expect(model.rows.map(\.name) == ["Jajka", "Majonez Winiary"])
        #expect(model.rows[0].spokenEcho == "2 sztuki")
        #expect(model.rows[0].macros == VoiceMealMacros(carbs: 10, fat: 20, protein: 30))
        #expect(model.totals == VoiceMealMacros(carbs: 15, fat: 30, protein: 45))
        #expect(model.canUse)
    }

    @Test("Parser error: failed, no rows") func parserError() async {
        let model = VoiceMealReviewModel(
            parser: FakeMealParser(result: .failure(MealParserError.http(status: 500))),
            lookup: FakeNutritionLookup()
        )
        await model.analyse(VoiceMealInput(transcript: "x"))
        #expect(model.phase == .failed("Meal analysis failed (HTTP 500)."))
        #expect(model.rows.isEmpty)
        #expect(!model.canUse)
    }

    @Test("One failing lookup among several: failed, no rows") func lookupError() async {
        let model = await ReviewFixtures.model(
            [ReviewFixtures.item("A"), ReviewFixtures.item("B"), ReviewFixtures.item("C")],
            lookup: FakeNutritionLookup(failingName: "B")
        )
        guard case .failed = model.phase else {
            Issue.record("expected failed, got \(model.phase)")
            return
        }
        #expect(model.rows.isEmpty)
    }

    @Test("Empty parser answer is a failure") func emptyAnswer() async {
        let model = await ReviewFixtures.model([])
        guard case .failed = model.phase else {
            Issue.record("expected failed")
            return
        }
    }

    // MARK: - Validation (F2)

    @Test("Implausible grams reject the whole result", arguments: [
        Double.nan,
        .infinity,
        0,
        -1,
        2000.5
    ]) func badGrams(grams: Double) async {
        let model = await ReviewFixtures.model([ReviewFixtures.item("Ok"), ReviewFixtures.item("Bad", grams: grams)])
        guard case .failed = model.phase else {
            Issue.record("expected failed for \(grams)")
            return
        }
        #expect(model.rows.isEmpty)
    }

    @Test("Boundary grams 2000 and 0.1 are accepted") func goodGramsBoundary() async {
        let model = await ReviewFixtures.model([ReviewFixtures.item("A", grams: 2000), ReviewFixtures.item("B", grams: 0.1)])
        #expect(model.phase == .ready)
    }

    @Test(
        "Implausible per-100 g values reject the whole result",
        arguments: [
            VoiceMealMacros(carbs: .nan, fat: 1, protein: 1),
            VoiceMealMacros(carbs: .infinity, fat: 1, protein: 1),
            VoiceMealMacros(carbs: -0.1, fat: 1, protein: 1),
            VoiceMealMacros(carbs: 1, fat: 100.1, protein: 0),
            VoiceMealMacros(carbs: 50, fat: 50, protein: 2.5)
        ]
    ) func badNutrition(per100g: VoiceMealMacros) async {
        let model = await ReviewFixtures.model([ReviewFixtures.item("A")], lookup: FakeNutritionLookup(per100g: per100g))
        guard case .failed = model.phase else {
            Issue.record("expected failed for \(per100g)")
            return
        }
        #expect(model.rows.isEmpty)
    }

    @Test("Per-100 g limits: 100 each and a sum of 102 are accepted") func nutritionBoundary() async {
        let a = await ReviewFixtures.model(
            [ReviewFixtures.item("A")],
            lookup: FakeNutritionLookup(per100g: VoiceMealMacros(carbs: 100, fat: 0, protein: 0))
        )
        #expect(a.phase == .ready)
        let b = await ReviewFixtures.model(
            [ReviewFixtures.item("A")],
            lookup: FakeNutritionLookup(per100g: VoiceMealMacros(carbs: 50, fat: 50, protein: 2))
        )
        #expect(b.phase == .ready)
    }

    // MARK: - Editing grams (F3)

    @Test("Editing grams updates row macros and totals") func editGrams() async {
        let model = await ReviewFixtures.model([ReviewFixtures.item("A", grams: 100), ReviewFixtures.item("B", grams: 100)])
        #expect(model.setGrams(200, for: model.rows[0].id))
        #expect(model.rows[0].macros.carbs == 20)
        #expect(model.totals.carbs == 30)
    }

    @Test(
        "Invalid grams are rejected and the previous value stays",
        arguments: [-5, 2000.5, Double.nan, .infinity, -.infinity]
    ) func rejectGrams(value: Double) async {
        let model = await ReviewFixtures.model([ReviewFixtures.item("A", grams: 100)])
        #expect(!model.setGrams(value, for: model.rows[0].id))
        #expect(model.rows[0].grams == 100)
        #expect(model.totals.carbs == 10)
    }

    @Test("Range ends 0 and 2000 are valid") func gramsRange() async {
        let model = await ReviewFixtures.model([ReviewFixtures.item("A")])
        #expect(model.setGrams(0, for: model.rows[0].id))
        #expect(model.setGrams(2000, for: model.rows[0].id))
        #expect(model.rows[0].grams == 2000)
    }

    @Test("Text edits: empty is 0 g, comma works, garbage and out-of-range are rejected") func textEdits() async {
        let model = await ReviewFixtures.model([ReviewFixtures.item("A", grams: 100)])
        let id = model.rows[0].id
        #expect(model.setGrams(text: "12,5", for: id))
        #expect(model.rows[0].grams == 12.5)
        #expect(!model.setGrams(text: "abc", for: id))
        #expect(!model.setGrams(text: "99999", for: id))
        #expect(!model.setGrams(text: "-3", for: id))
        #expect(!model.setGrams(text: "nan", for: id))
        #expect(model.rows[0].grams == 12.5)
        #expect(model.setGrams(text: "", for: id))
        #expect(model.rows[0].grams == 0)
        #expect(model.totals == .zero)
    }

    @Test("Unknown row id is rejected") func unknownId() async {
        let model = await ReviewFixtures.model([ReviewFixtures.item("A")])
        #expect(!model.setGrams(10, for: UUID()))
    }

    @Test("Removing a row updates totals; no rows disables Use") func remove() async {
        let model = await ReviewFixtures.model([ReviewFixtures.item("A"), ReviewFixtures.item("B")])
        model.remove(model.rows[0].id)
        #expect(model.rows.count == 1)
        #expect(model.totals.carbs == 10)
        model.remove(model.rows[0].id)
        #expect(model.totals == .zero)
        #expect(!model.canUse)
    }

    @Test("Estimate flags: LLM source, assumption, or none") func estimates() async {
        let exact = await ReviewFixtures.model([ReviewFixtures.item("A")])
        #expect(!exact.containsEstimates)
        let llm = await ReviewFixtures.model([ReviewFixtures.item("A")], lookup: FakeNutritionLookup(source: .llmEstimate))
        #expect(llm.containsEstimates)
        let assumed = await ReviewFixtures.model([ReviewFixtures.item("A", assumption: "1 jajko ≈ 50 g")])
        #expect(assumed.rows[0].isEstimate)
    }

    @Test("Confidence 0.59 is an estimate, 0.6 is not") func confidenceBoundary() async {
        let low = await ReviewFixtures.model([ReviewFixtures.item("A", confidence: 0.59)])
        #expect(low.rows[0].isEstimate)
        #expect(low.containsEstimates)
        let ok = await ReviewFixtures.model([ReviewFixtures.item("A", confidence: 0.6)])
        #expect(!ok.rows[0].isEstimate)
        #expect(!ok.containsEstimates)
    }

    @Test("Edit name") func editName() async {
        let model = await ReviewFixtures.model([ReviewFixtures.item("A")])
        model.setName("Omlet", for: model.rows[0].id)
        #expect(model.rows[0].name == "Omlet")
    }

    // MARK: - Stale results (F4)

    @Test("A slow first analyse never overwrites a newer, faster one") func staleResultLoses() async {
        let model = VoiceMealReviewModel(parser: SlowThenFastParser(), lookup: FakeNutritionLookup())
        let first = Task { await model.analyse(VoiceMealInput(transcript: "slow")) }
        while model.phase != .analysing { await Task.yield() }
        await model.analyse(VoiceMealInput(transcript: "fast"))
        #expect(model.rows.map(\.name) == ["Fast"])
        await first.value
        #expect(model.phase == .ready)
        #expect(model.rows.map(\.name) == ["Fast"])
    }

    @Test("A stale failure does not overwrite a newer success") func staleFailureLoses() async {
        let model = VoiceMealReviewModel(parser: FailingSlowParser(), lookup: FakeNutritionLookup())
        let first = Task { await model.analyse(VoiceMealInput(transcript: "slow")) }
        while model.phase != .analysing { await Task.yield() }
        await model.analyse(VoiceMealInput(transcript: "fast"))
        await first.value
        #expect(model.phase == .ready)
        #expect(model.rows.map(\.name) == ["Fast"])
    }

    @Test("A failing analyse after a ready state clears the old rows") func failureClearsOldRows() async {
        let ready = await ReviewFixtures.model([ReviewFixtures.item("A")])
        #expect(ready.phase == .ready)
        let model = VoiceMealReviewModel(parser: FailingSlowParser(), lookup: FakeNutritionLookup())
        await model.analyse(VoiceMealInput(transcript: "fast"))
        #expect(model.rows.count == 1)
        await model.analyse(VoiceMealInput(transcript: "slow"))
        guard case .failed = model.phase else {
            Issue.record("expected failed")
            return
        }
        #expect(model.rows.isEmpty)
        #expect(!model.canUse)
    }

    @Test("Display helpers never trap on non-finite or huge values") func safeFormatting() {
        #expect(VoiceMealReviewRow.wholeString(.nan) == "–")
        #expect(VoiceMealReviewRow.wholeString(.infinity) == "–")
        #expect(VoiceMealReviewRow.wholeString(1E300) == "–")
        #expect(VoiceMealReviewRow.format(.infinity) == "–")
        #expect(VoiceMealReviewRow.format(1E300) == "1e+300")
        #expect(VoiceMealReviewRow.wholeString(2.5) == "3")
    }
}

@Suite("Voice meal fill target") @MainActor struct VoiceMealFillTargetTests {
    @Test("Use replaces macros with rounded totals and sets the note") func use() async {
        let model = await ReviewFixtures.model([
            ReviewFixtures.item("Jajka", quantity: 2, unit: "sztuki", grams: 100),
            ReviewFixtures.item("Majonez", brand: "Winiary", unit: "łyżka", grams: 15)
        ])
        let target = FakeFillTarget()
        #expect(model.use(on: target))
        // 10+1.5 carbs, 20+3 fat, 30+4.5 protein -> standard rounding, .5 up
        #expect(target.carbs == 12)
        #expect(target.fat == 23)
        #expect(target.protein == 35)
        #expect(target.note == "Jajka 2 sztuki (100 g), Majonez Winiary 1 łyżka (15 g)")
    }

    @Test("A photo-assisted meal ends the item list with ' · foto'") func photoTag() async {
        let model = VoiceMealReviewModel(
            parser: FakeMealParser(result: .success([ReviewFixtures.item("Jajka", quantity: 2, unit: "sztuki")])),
            lookup: FakeNutritionLookup()
        )
        await model.analyse(VoiceMealInput(transcript: "x", imageJPEG: Data([0xFF, 0xD8])))
        #expect(model.usesPhoto)
        let target = FakeFillTarget()
        #expect(model.use(on: target))
        #expect(target.note == "Jajka 2 sztuki (100 g) · foto")
        let other = FakeFillTarget()
        other.note = "obiad"
        model.use(on: other)
        #expect(other.note == "obiad · Jajka 2 sztuki (100 g) · foto")
    }

    @Test(
        "Photo-only: every row is an estimate even with no assumption and high confidence; tag ' · tylko foto'"
    ) func photoOnlyEstimatesAndTag() async {
        let model = VoiceMealReviewModel(
            parser: FakeMealParser(result: .success([ReviewFixtures.item("Jajka", quantity: 2, unit: "sztuki")])),
            lookup: FakeNutritionLookup()
        )
        await model.analyse(VoiceMealInput(transcript: nil, imageJPEG: Data([0xFF, 0xD8])))
        #expect(model.isPhotoOnly)
        #expect(model.rows.allSatisfy { $0.isEstimate })
        #expect(model.containsEstimates)
        let target = FakeFillTarget()
        #expect(model.use(on: target))
        #expect(target.note == "Jajka 2 sztuki (100 g) · tylko foto")
        // Blank words count as no words.
        await model.analyse(VoiceMealInput(transcript: "  ", imageJPEG: Data([0xFF, 0xD8])))
        #expect(model.isPhotoOnly)
    }

    @Test("Voice, then add photo: note ends with ' · foto'") func voiceThenPhoto() async {
        let model = VoiceMealReviewModel(
            parser: FakeMealParser(result: .success([ReviewFixtures.item("Jajka", quantity: 2, unit: "sztuki")])),
            lookup: FakeNutritionLookup()
        )
        await model.analyse(VoiceMealInput(transcript: "dwa jajka"))
        await model.analyse(VoiceMealInput(transcript: "dwa jajka", imageJPEG: Data([1])))
        #expect(!model.isPhotoOnly)
        let target = FakeFillTarget()
        #expect(model.use(on: target))
        #expect(target.note.hasSuffix(" · foto"))
        #expect(!target.note.hasSuffix("tylko foto"))
    }

    @Test("Voice, photo, replace photo: still ' · foto', never 'tylko foto'") func voiceReplacePhoto() async {
        let model = VoiceMealReviewModel(
            parser: FakeMealParser(result: .success([ReviewFixtures.item("Jajka")])),
            lookup: FakeNutritionLookup()
        )
        await model.analyse(VoiceMealInput(transcript: "jajka"))
        await model.analyse(VoiceMealInput(transcript: "jajka", imageJPEG: Data([1])))
        await model.analyse(VoiceMealInput(transcript: "jajka", imageJPEG: Data([2])))
        let target = FakeFillTarget()
        #expect(model.use(on: target))
        #expect(target.note.hasSuffix(" · foto"))
        #expect(!target.note.contains("tylko"))
    }

    @Test(
        "Photo-only: after editing grams and removing a row every remaining row is still an estimate"
    ) func photoOnlyEditsKeepEstimates() async throws {
        let model = VoiceMealReviewModel(
            parser: FakeMealParser(result: .success([
                ReviewFixtures.item("A"),
                ReviewFixtures.item("B"),
                ReviewFixtures.item("C")
            ])),
            lookup: FakeNutritionLookup()
        )
        await model.analyse(VoiceMealInput(transcript: nil, imageJPEG: Data([1])))
        let first = try #require(model.rows.first)
        let last = try #require(model.rows.last)
        #expect(model.setGrams(42, for: first.id))
        model.remove(last.id)
        #expect(model.rows.count == 2)
        #expect(model.rows.allSatisfy { $0.isEstimate })
        #expect(model.containsEstimates)
    }

    @Test("Voice, then a photo that fails: no rows, Use refused") func voiceThenFailingPhoto() async {
        let model = VoiceMealReviewModel(parser: PhotoFailingParser(), lookup: FakeNutritionLookup())
        await model.analyse(VoiceMealInput(transcript: "x"))
        #expect(model.canUse)
        await model.analyse(VoiceMealInput(transcript: "x", imageJPEG: Data([1])))
        #expect(model.rows.isEmpty)
        let target = FakeFillTarget()
        #expect(!model.use(on: target))
    }

    @Test("Voice-only rows are not forced to estimates") func voiceOnlyNotForced() async {
        let model = VoiceMealReviewModel(
            parser: FakeMealParser(result: .success([ReviewFixtures.item("Jajka")])),
            lookup: FakeNutritionLookup()
        )
        await model.analyse(VoiceMealInput(transcript: "x"))
        #expect(!model.isPhotoOnly)
        #expect(!model.containsEstimates)
    }

    @Test("Photo analysis failing after a ready voice review: no rows, no Use, target untouched") func photoFailureAfterReady() async {
        let model = await ReviewFixtures.model([ReviewFixtures.item("Jajka")])
        #expect(model.canUse)
        let failing = VoiceMealReviewModel(
            parser: PhotoFailingParser(), lookup: FakeNutritionLookup()
        )
        await failing.analyse(VoiceMealInput(transcript: "x"))
        #expect(failing.canUse)
        await failing.analyse(VoiceMealInput(transcript: "x", imageJPEG: Data([0xFF, 0xD8])))
        #expect(failing.rows.isEmpty)
        #expect(!failing.canUse)
        let target = FakeFillTarget()
        target.note = "obiad"
        #expect(!failing.use(on: target))
        #expect(target.note == "obiad")
        #expect(target.carbs == 99 && target.fat == 99 && target.protein == 99)
    }

    @Test("Delayed voice result after a newer photo result: photo result stays, tag present") func staleVoiceLosesToPhoto() async {
        let model = VoiceMealReviewModel(parser: SlowVoiceFastPhotoParser(), lookup: FakeNutritionLookup())
        let voice = Task { await model.analyse(VoiceMealInput(transcript: "slow")) }
        try? await Task.sleep(for: .milliseconds(50))
        await model.analyse(VoiceMealInput(transcript: "slow", imageJPEG: Data([0xFF, 0xD8])))
        await voice.value
        #expect(model.phase == .ready)
        #expect(model.rows.map(\.name) == ["Photo"])
        #expect(model.usesPhoto)
        let target = FakeFillTarget()
        #expect(model.use(on: target))
        #expect(target.note.hasSuffix(" · foto"))
    }

    @Test("Voice-only note has no photo tag") func noPhotoTag() async {
        let model = await ReviewFixtures.model([ReviewFixtures.item("Jajka", quantity: 2, unit: "sztuki")])
        #expect(!model.usesPhoto)
        let target = FakeFillTarget()
        model.use(on: target)
        #expect(!target.note.contains("foto"))
    }

    @Test("Existing note is kept, new list appended after ' · '") func appendNote() async {
        let model = await ReviewFixtures.model([ReviewFixtures.item("Jajka", quantity: 2, unit: "sztuki")])
        let target = FakeFillTarget()
        target.note = "obiad"
        model.use(on: target)
        #expect(target.note == "obiad · Jajka 2 sztuki (100 g)")
    }

    @Test("0 g rows stay out of the note but the rest is used") func zeroGramsLeftOut() async {
        let model = await ReviewFixtures.model([ReviewFixtures.item("A"), ReviewFixtures.item("B")])
        model.setGrams(0, for: model.rows[0].id)
        let target = FakeFillTarget()
        #expect(model.use(on: target))
        #expect(target.note == "B 1 szt (100 g)")
        #expect(target.carbs == 10)
    }

    @Test("All rows at 0 g: Use is not possible and the target is untouched") func allZero() async {
        let model = await ReviewFixtures.model([ReviewFixtures.item("A")])
        model.setGrams(0, for: model.rows[0].id)
        #expect(!model.canUse)
        let target = FakeFillTarget()
        #expect(!model.use(on: target))
        #expect(target.note.isEmpty)
        #expect(target.carbs == 99)
    }

    @Test("Rounding: standard, 0.49 -> 0, 0.5 -> 1, 2.4 -> 2, 2.5 -> 3") func rounding() {
        #expect(VoiceMealReviewModel.wholeGrams(0.49) == 0)
        #expect(VoiceMealReviewModel.wholeGrams(0.5) == 1)
        #expect(VoiceMealReviewModel.wholeGrams(2.4) == 2)
        #expect(VoiceMealReviewModel.wholeGrams(2.5) == 3)
    }

    @Test("A non-zero total under 0.5 g rounds to 0 (documented rule)") func tinyTotalRoundsToZero() async {
        // 1 g of food at 10 g carbs/100 g = 0.1 g carbs
        let model = await ReviewFixtures.model([ReviewFixtures.item("A", grams: 1)])
        #expect(model.totals.carbs > 0)
        let target = FakeFillTarget()
        #expect(model.use(on: target))
        #expect(target.carbs == 0)
    }

    @Test(
        "Non-finite or huge values give nil, never a trap",
        arguments: [Double.nan, .infinity, -.infinity, 1E300]
    ) func wholeGramsSafe(value: Double) {
        #expect(VoiceMealReviewModel.wholeGrams(value) == nil)
    }

    @Test("Failed phase: target untouched (carbs, fat, protein, note)") func untouchedWhenFailed() async {
        let model = await ReviewFixtures.model([ReviewFixtures.item("A")], lookup: FakeNutritionLookup(failingName: "A"))
        let target = FakeFillTarget()
        target.note = "keep"
        #expect(!model.use(on: target))
        #expect(target.carbs == 99)
        #expect(target.fat == 99)
        #expect(target.protein == 99)
        #expect(target.note == "keep")
    }

    @Test("Macros scale from per-100 g") func scaled() {
        #expect(
            VoiceMealMacros(carbs: 50, fat: 10, protein: 4)
                .scaled(toGrams: 30) == VoiceMealMacros(carbs: 15, fat: 3, protein: 1.2)
        )
    }
}
