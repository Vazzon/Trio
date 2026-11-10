import Foundation
import Testing

@testable import Trio

/// Answers each call with the next scripted list; the last list repeats.
private final class ScriptedMealParser: MealParser, @unchecked Sendable {
    private var answers: [[ParsedFoodItem]]
    init(_ answers: [[ParsedFoodItem]]) { self.answers = answers }
    func parse(_: VoiceMealInput) async throws -> [ParsedFoodItem] {
        answers.count > 1 ? answers.removeFirst() : answers[0]
    }
}

/// Deterministic generator for the property test (SplitMix64).
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite("Voice meal re-analysis") @MainActor struct VoiceMealReanalysisTests {
    private let photo = VoiceMealInput(transcript: "x", imageJPEG: Data([1]))

    private func model(_ answers: [[ParsedFoodItem]]) async -> VoiceMealReviewModel {
        let model = VoiceMealReviewModel(parser: ScriptedMealParser(answers), lookup: FakeNutritionLookup())
        await model.analyse(VoiceMealInput(transcript: "x"))
        return model
    }

    // MARK: A1 — an untouched same-food row is carried, never lost

    @Test("Two chleb, edit one to 100 g, photo: both stay (edited 100 g + untouched 80 g)") func duplicateChleb() async throws {
        let items = [ReviewFixtures.item("Chleb", grams: 50), ReviewFixtures.item("Chleb", grams: 80)]
        let model = await model([items])
        let edited = model.rows[0]
        let untouched = model.rows[1]
        #expect(model.setGrams(100, for: edited.id))
        await model.analyse(photo)
        #expect(model.phase == .ready)
        #expect(model.rows.map(\.id) == [edited.id, untouched.id])
        #expect(model.rows.map(\.grams) == [100, 80])
        #expect(model.rows.map(\.kept) == [.edited, .carried])
        // Carried is not "edited by you".
        #expect(model.rows.map(\.isLocked) == [true, false])
        #expect(abs(model.totals.carbs - 18) < 0.001)
    }

    @Test(
        "Jajka vs Jajka sadzone (subset match): editing either keeps the other",
        arguments: [("Jajka", "Jajka sadzone"), ("Jajka sadzone", "Jajka")]
    ) func subsetSibling(edited editedName: String, untouched untouchedName: String) async throws {
        let model = await model([[ReviewFixtures.item(editedName, grams: 100), ReviewFixtures.item(untouchedName, grams: 60)]])
        let edited = try #require(model.rows.first { $0.name == editedName })
        let untouched = try #require(model.rows.first { $0.name == untouchedName })
        #expect(model.setGrams(120, for: edited.id))
        await model.analyse(photo)
        #expect(model.rows.map(\.id) == [edited.id, untouched.id])
        #expect(model.rows.map(\.grams) == [120, 60])
        #expect(model.rows.last?.kept == .carried)
    }

    @Test("A carried row survives a second photo") func carriedTwice() async throws {
        let items = [ReviewFixtures.item("Chleb", grams: 50), ReviewFixtures.item("Chleb", grams: 80)]
        let model = await model([items])
        let untouched = model.rows[1]
        #expect(model.setGrams(100, for: model.rows[0].id))
        await model.analyse(photo)
        await model.analyse(photo)
        #expect(model.rows.map(\.grams) == [100, 80])
        #expect(model.rows.last?.id == untouched.id)
    }

    @Test("Untouched sibling of a removed food is carried, not dropped") func siblingOfRemoved() async throws {
        let model = await model([[ReviewFixtures.item("Ser pleśniowy", grams: 30), ReviewFixtures.item("Ser", grams: 40)]])
        let blue = try #require(model.rows.first { $0.name == "Ser pleśniowy" })
        let plain = try #require(model.rows.first { $0.name == "Ser" })
        model.remove(blue.id)
        await model.analyse(photo)
        #expect(model.rows.map(\.id) == [plain.id])
        #expect(model.rows.first?.grams == 40)
    }

    @Test(
        "Invariant: no row visible before a photo disappears unless the user removed it",
        arguments: 0 ..< 200 as Range<UInt64>
    ) func noRowDisappears(seed: UInt64) async throws {
        var rng = SeededGenerator(state: seed)
        let pool = [
            "Chleb", "Jajka", "Jajka sadzone", "Mleko", "Mleko kokosowe", "Ser", "Ser pleśniowy", "Masło", "Pomidor", "Kawa"
        ]
        let initial = (0 ..< Int.random(in: 2 ... 6, using: &rng)).map { _ in
            ReviewFixtures.item(pool.randomElement(using: &rng)!, grams: Double(Int.random(in: 10 ... 300, using: &rng)))
        }
        let extras = (0 ..< Int.random(in: 0 ... 4, using: &rng)).map { _ in
            ReviewFixtures.item(pool.randomElement(using: &rng)!, grams: Double(Int.random(in: 10 ... 300, using: &rng)))
        }
        // The photo answer re-parses the transcript (all initial foods) plus random overlapping foods, shuffled.
        let model = await model([initial, (initial + extras).shuffled(using: &rng)])
        var removed: Set<UUID> = []
        for row in model.rows {
            switch Int.random(in: 0 ..< 4, using: &rng) {
            case 0: model.setGrams(Double(Int.random(in: 1 ... 500, using: &rng)), for: row.id)
            case 1: model.setName(pool.randomElement(using: &rng)!, for: row.id)
            case 2 where model.rows.count > 1:
                model.remove(row.id)
                removed.insert(row.id)
            default: break
            }
        }
        let before = model.rows
        let edited = before.filter(\.isLocked)
        await model.analyse(photo)
        #expect(model.phase == .ready, "seed \(seed)")
        for row in before {
            let keptVerbatim = model.rows.contains { $0 == row }
            let refined = model.rows.contains { VoiceMealText.sameFood($0.name, row.name) }
            #expect(keptVerbatim || refined, "seed \(seed): \(row.name) \(row.grams) g disappeared")
        }
        for row in edited {
            #expect(model.rows.contains { $0.id == row.id && $0.grams == row.grams && $0.name == row.name }, "seed \(seed)")
        }
        #expect(!model.rows.contains { removed.contains($0.id) }, "seed \(seed)")
        // A row only shows "edited by you" when the user edited it.
        #expect(Set(model.rows.filter(\.isLocked).map(\.id)) == Set(edited.map(\.id)), "seed \(seed)")
    }

    // MARK: A2 — dropped photo items are listed

    @Test(
        "A photo item dropped as the same food as an edited row is listed",
        arguments: [("Mleko kokosowe", "mleko"), ("Ser pleśniowy", "ser")]
    ) func skippedNotice(edited editedName: String, photoItem: String) async throws {
        let model = await model([[ReviewFixtures.item(editedName, grams: 200)], [ReviewFixtures.item(photoItem, grams: 100)]])
        #expect(model.setGrams(150, for: model.rows[0].id))
        await model.analyse(photo)
        #expect(model.skippedFromPhoto == [photoItem])
        #expect(model.rows.map(\.name) == [editedName])
    }

    @Test("No drops, no notice; the notice clears on the next analysis") func noticeClears() async throws {
        let model = await model([
            [ReviewFixtures.item("Mleko kokosowe")],
            [ReviewFixtures.item("Mleko"), ReviewFixtures.item("mleko")],
            [ReviewFixtures.item("Pomidor")]
        ])
        #expect(model.skippedFromPhoto.isEmpty)
        #expect(model.setGrams(150, for: model.rows[0].id))
        await model.analyse(photo)
        #expect(model.skippedFromPhoto == ["Mleko"])
        await model.analyse(photo)
        #expect(model.skippedFromPhoto.isEmpty)
        #expect(model.rows.map(\.name) == ["Mleko kokosowe", "Pomidor"])
    }

    // MARK: A3 — a renamed row is an estimate and names its macro source

    @Test("Rename: estimate, macros unchanged, labelled with the parsed food") func renameIsEstimate() async throws {
        let model = await model([[ReviewFixtures.item("Majonez", brand: "Winiary", grams: 15)]])
        let row = model.rows[0]
        #expect(!row.isEstimate)
        #expect(row.macrosSourceName == nil)
        model.setName("Ketchup", for: row.id)
        let renamed = try #require(model.rows.first)
        #expect(renamed.isEstimate)
        #expect(model.containsEstimates)
        #expect(renamed.macrosSourceName == "Majonez Winiary")
        #expect(renamed.macros == row.macros)
    }

    @Test("A case or spacing-only rename is not a different food") func cosmeticRename() async throws {
        let model = await model([[ReviewFixtures.item("Jajka")]])
        model.setName("  jajka ", for: model.rows[0].id)
        #expect(model.rows[0].macrosSourceName == nil)
        #expect(!model.rows[0].isEstimate)
    }

    @Test(
        "Polish strings for the notice and the macro source",
        arguments: [
            (
                "Skipped from the photo (same as rows you changed): %@",
                "Pominięte ze zdjęcia (to samo co zmienione przez Ciebie pozycje): %1$@"
            ),
            ("macros from: %@", "makro z: %1$@")
        ]
    ) func polishStrings(key: String, expected: String) throws {
        let path = try #require(Bundle.main.path(forResource: "pl", ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        #expect(bundle.localizedString(forKey: key, value: nil, table: nil) == expected)
    }
}
