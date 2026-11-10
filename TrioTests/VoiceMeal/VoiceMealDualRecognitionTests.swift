import Foundation
import Testing

@testable import Trio

private let pl = Locale(identifier: "pl-PL")
private let en = Locale(identifier: "en-US")

private func candidate(_ locale: Locale, _ text: String, _ confidence: Double) -> VoiceMeal.TranscriptCandidate {
    .init(locale: locale, text: text, confidence: confidence)
}

@Suite("Voice meal transcript choice") struct VoiceMealTranscriptChoiceTests {
    @Test("Polish speech: '2 jajka' beats the English recognizer's 'two yaya'") func polishSpeech() {
        let winner = VoiceMeal.pickTranscript(candidates: [
            candidate(pl, "2 jajka", 0.9), candidate(en, "two yaya", 0.4)
        ])
        #expect(winner?.locale == pl)
    }

    @Test("Same word in both: app language wins at equal confidence") func sameWord() {
        #expect(VoiceMeal.pickTranscript(candidates: [candidate(pl, "kebab", 0.7), candidate(en, "kebab", 0.7)])?.locale == pl)
        #expect(VoiceMeal.pickTranscript(candidates: [candidate(en, "kebab", 0.7), candidate(pl, "kebab", 0.7)])?.locale == en)
    }

    @Test("English speech with a Polish app language: 'one egg' beats 'łan egg' on confidence") func englishSpeech() {
        let winner = VoiceMeal.pickTranscript(candidates: [
            candidate(pl, "łan egg", 0.3), candidate(en, "one egg", 0.9)
        ])
        #expect(winner?.locale == en)
    }

    @Test("A clear English win: 0.9 against 0.4") func clearEnglishWin() {
        let winner = VoiceMeal.pickTranscript(candidates: [
            candidate(pl, "tu eks i spud kofi wit milk", 0.4),
            candidate(en, "two eggs and a spoon of mayonnaise with coffee", 0.9)
        ])
        #expect(winner?.locale == en)
    }

    @Test("All confidences 0: the app language wins") func allZero() {
        #expect(VoiceMeal.pickTranscript(candidates: [candidate(pl, "dwa jajka", 0), candidate(en, "two yaya", 0)])?.locale == pl)
        #expect(VoiceMeal.pickTranscript(candidates: [candidate(en, "two eggs", 0), candidate(pl, "dwa jajka", 0)])?.locale == en)
    }

    @Test("Margin: the other needs 1.25x AND +0.15", arguments: [
        (0.4, 0.56, true),
        (0.4, 0.54, false), // ratio ok, gap 0.14
        (0.8, 0.9, false), // gap ok-ish, ratio 1.125
        (0.1, 0.14, false), // ratio 1.4, gap 0.04
        (0.0, 0.3, true),
        (0.5, 0.5, false),
        (0.9, 0.4, false)
    ] as [(Double, Double, Bool)]) func margin(app: Double, other: Double, otherWins: Bool) {
        let winner = VoiceMeal.pickTranscript(candidates: [
            candidate(pl, "dwa jajka", app), candidate(en, "two eggs", other)
        ])
        #expect((winner?.locale == en) == otherWins)
    }

    @Test("Veto: long other text that does not read as its own language cannot win") func veto() {
        // The Polish recognizer returned English-looking words: not Polish, so it cannot win on confidence.
        let winner = VoiceMeal.pickTranscript(candidates: [
            candidate(en, "two eggs", 0.2),
            candidate(pl, "two eggs and a spoon of mayonnaise with coffee", 0.9)
        ])
        #expect(winner?.locale == en)
    }

    @Test("Short text is not vetoed (under 10 letters)") func shortNotVetoed() {
        let winner = VoiceMeal.pickTranscript(candidates: [candidate(pl, "kebab", 0.2), candidate(en, "one egg", 0.9)])
        #expect(winner?.locale == en)
    }

    @Test("An empty transcript loses, whichever side it is on") func emptyLoses() {
        #expect(VoiceMeal.pickTranscript(candidates: [
            candidate(pl, "", 0.9), candidate(en, "two eggs and toast", 0.5)
        ])?.locale == en)
        #expect(VoiceMeal.pickTranscript(candidates: [
            candidate(pl, "dwa jajka i chleb", 0.5), candidate(en, "  ", 0.9)
        ])?.locale == pl)
    }

    @Test("All empty returns the app language; no candidates returns nil") func allEmpty() {
        #expect(VoiceMeal.pickTranscript(candidates: [candidate(en, "", 0), candidate(pl, "", 0)])?.locale == en)
        #expect(VoiceMeal.pickTranscript(candidates: []) == nil)
    }

    @Test("Language probability is constrained to Polish and English") func probability() {
        #expect(VoiceMeal.languageProbability(of: "dwa jajka i łyżka majonezu na chlebie", in: .polish) > 0.8)
        #expect(VoiceMeal.languageProbability(of: "two eggs and a spoon of mayonnaise on bread", in: .english) > 0.8)
    }

    @Test("Confidence outside 0...1 is clamped") func clamped() {
        // 7 acts as 1: still a win over 0.4 and over a clamped -3 (= 0).
        #expect(
            VoiceMeal.pickTranscript(candidates: [candidate(pl, "dwa jajka", 0.4), candidate(en, "two eggs", 7)])?
                .locale == en
        )
        #expect(
            VoiceMeal.pickTranscript(candidates: [candidate(pl, "dwa jajka", -3), candidate(en, "two eggs", -2)])?
                .locale == pl
        )
    }
}

@Suite("Voice meal dual recognition") struct VoiceMealDualRecognitionTests {
    @Test("Second locale only when both are available and on-device", arguments: [
        ("pl-PL", true, true, true, "en-US"),
        ("en-US", true, true, true, "pl-PL"),
        ("pl-PL", true, false, true, nil),
        ("pl-PL", false, true, true, nil),
        ("pl-PL", true, true, false, nil),
        ("en-US", true, true, false, nil)
    ] as [(String, Bool, Bool, Bool, String?)]) func secondary(
        app: String, otherAvailable: Bool, otherOnDevice: Bool, appOnDevice: Bool, expected: String?
    ) {
        let appLocale = Locale(identifier: app)
        let result = VoiceMeal.secondaryRecognitionLocale(
            appLocale: appLocale,
            isAvailable: { $0 == appLocale || otherAvailable },
            supportsOnDevice: { $0 == appLocale ? appOnDevice : otherOnDevice }
        )
        #expect(result?.identifier == expected)
    }

    private func feed(
        _ collector: inout VoiceMealDualCollector, secondary: Bool, _ text: String?, confidence: Float = 0.8,
        ended: Bool = false, final: Bool = false, failed: Bool = false, stopping: Bool = false
    ) -> VoiceMealDualCollector.Update {
        collector.apply(
            secondaryChannel: secondary, text: text, segmentConfidences: text == nil ? [] : [confidence],
            utteranceEnded: ended, isFinal: final, failed: failed, stopping: stopping
        )
    }

    @Test(
        "Second recognizer errors after Stop: a channel with text is kept, an empty one is dropped"
    ) func secondaryErrorAfterStop() {
        var withText = VoiceMealDualCollector(primary: en, secondary: pl)
        _ = feed(&withText, secondary: true, "dwa jajka i chleb", confidence: 0.9)
        let kept = feed(&withText, secondary: true, nil, failed: true, stopping: true)
        #expect(!kept.droppedSecondary)
        #expect(withText.secondary?.finished == true)
        _ = feed(&withText, secondary: false, "two yeah cuz and bread", confidence: 0.3, ended: true, final: true)
        #expect(withText.allFinished)
        #expect(withText.pickedText == "dwa jajka i chleb")

        var empty = VoiceMealDualCollector(primary: en, secondary: pl)
        let dropped = feed(&empty, secondary: true, nil, failed: true, stopping: true)
        #expect(dropped.droppedSecondary)
        #expect(empty.secondary == nil)

        // Before Stop the session simply goes on with one recognizer.
        var live = VoiceMealDualCollector(primary: en, secondary: pl)
        _ = feed(&live, secondary: true, "dwa jajka")
        #expect(feed(&live, secondary: true, nil, failed: true).droppedSecondary)
    }

    @Test(
        "Two candidates arrive; after both finish the better one is returned, partials come from the app language"
    ) func twoCandidates() {
        var collector = VoiceMealDualCollector(primary: en, secondary: pl)
        let partial = feed(&collector, secondary: false, "to", confidence: 0)
        #expect(partial.partial == "to")
        let other = feed(&collector, secondary: true, "dwa jajka i chleb", confidence: 0.9)
        #expect(other.partial == nil)
        #expect(!collector.allFinished)
        _ = feed(&collector, secondary: false, "two yeah cuz and bread", confidence: 0.3, ended: true, final: true)
        #expect(!collector.allFinished)
        _ = feed(&collector, secondary: true, "dwa jajka i chleb", confidence: 0.9, ended: true, final: true)
        #expect(collector.allFinished)
        #expect(collector.pickedText == "dwa jajka i chleb")
        #expect(collector.stopResult() == .success("dwa jajka i chleb"))
    }

    @Test("Segments after a pause are joined per recognizer") func segmentJoining() {
        var collector = VoiceMealDualCollector(primary: pl, secondary: nil)
        _ = feed(&collector, secondary: false, "dwa jajka", ended: true)
        _ = feed(&collector, secondary: false, "i chleb")
        #expect(collector.primary.latest == "dwa jajka i chleb")
    }

    @Test("A failing second recognizer is dropped silently; the session goes on with one") func secondaryFails() {
        var collector = VoiceMealDualCollector(primary: pl, secondary: en)
        let update = feed(&collector, secondary: true, nil, failed: true)
        #expect(update.droppedSecondary)
        #expect(!update.primaryEnded)
        #expect(collector.secondary == nil)
        _ = feed(&collector, secondary: false, "dwa jajka", final: true)
        #expect(collector.allFinished)
        #expect(collector.stopResult() == .success("dwa jajka"))
    }

    @Test("Results of a dropped second recognizer are ignored") func lateSecondaryResult() {
        var collector = VoiceMealDualCollector(primary: pl, secondary: en)
        _ = feed(&collector, secondary: true, nil, failed: true)
        let late = feed(&collector, secondary: true, "two eggs", final: true)
        #expect(late == VoiceMealDualCollector.Update())
        #expect(collector.pickedText == "")
    }

    @Test("Error of the app-language recognizer fails, even with a partial") func primaryFails() {
        var collector = VoiceMealDualCollector(primary: pl, secondary: en)
        _ = feed(&collector, secondary: false, "dwa jajka")
        let update = feed(&collector, secondary: false, nil, failed: true)
        #expect(update.primaryEnded)
        #expect(update.primaryFailed)
    }

    @Test("After Stop: nothing usable from any recognizer is a failure, a partial is kept") func stopResults() {
        var empty = VoiceMealDualCollector(primary: pl, secondary: en)
        _ = feed(&empty, secondary: false, nil, failed: true)
        _ = feed(&empty, secondary: true, nil, failed: true)
        #expect(empty.stopResult() == .failure(.recognitionFailed))

        var partial = VoiceMealDualCollector(primary: pl, secondary: nil)
        _ = feed(&partial, secondary: false, "dwa jajka")
        _ = feed(&partial, secondary: false, nil, failed: true)
        #expect(partial.stopResult() == .success("dwa jajka"))

        var final = VoiceMealDualCollector(primary: pl, secondary: nil)
        _ = feed(&final, secondary: false, nil, final: true)
        #expect(final.stopResult() == .success(""))
    }

    @Test("Partials report confidence 0: it does not drag the average down") func zeroConfidence() {
        var collector = VoiceMealDualCollector(primary: pl, secondary: nil)
        _ = feed(&collector, secondary: false, "dwa", confidence: 0)
        #expect(collector.primary.confidence == 0)
        _ = feed(&collector, secondary: false, "dwa jajka", confidence: 0.9, ended: true, final: true)
        #expect(abs(collector.primary.confidence - 0.9) < 0.001)
    }
}
