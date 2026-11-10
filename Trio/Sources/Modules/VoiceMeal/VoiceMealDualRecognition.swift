import Foundation
import NaturalLanguage

/// Automatic Polish/English detection: the same audio goes to two on-device recognizers and the better
/// transcript wins after Stop. Pure logic lives here; `VoiceMealSpeechCapture` only wires it to Apple's stack.
extension VoiceMeal {
    /// One recognizer's answer. `confidence` is the average segment confidence (0...1).
    struct TranscriptCandidate: Equatable {
        var locale: Locale
        var text: String
        var confidence: Double
    }

    /// The second locale to listen for next to the app-language one, or nil for the single-locale path.
    /// Only when BOTH run fully on-device: audio is never sent to a server for the guess. If the app-language
    /// locale has no on-device model the old single path (and its one-time server consent) stays untouched.
    static func secondaryRecognitionLocale(
        appLocale: Locale,
        isAvailable: (Locale) -> Bool,
        supportsOnDevice: (Locale) -> Bool
    ) -> Locale? {
        guard supportsOnDevice(appLocale) else { return nil }
        let other = Locale(identifier: appLocale.identifier == "pl-PL" ? "en-US" : "pl-PL")
        return isAvailable(other) && supportsOnDevice(other) ? other : nil
    }

    /// NLLanguageRecognizer's probability (0...1) that `text` is in `language`, constrained to Polish/English.
    static func languageProbability(of text: String, in language: NLLanguage) -> Double {
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = [.polish, .english]
        recognizer.processString(text)
        return recognizer.languageHypotheses(withMaximum: 2)[language] ?? 0
    }

    /// Margin the other-language candidate must clear over the app-language one.
    static let otherLanguageConfidenceRatio = 1.25
    static let otherLanguageConfidenceGap = 0.15
    /// Below this many letters NLLanguageRecognizer is noise, so the veto does not apply.
    static let languageVetoMinLetters = 10

    /// Picks the better transcript. `candidates[0]` MUST be the app-language one.
    ///
    /// Each recognizer writes words in ITS OWN language, so the text alone never says which language was
    /// spoken. The signal is the recognizers' own average segment confidence:
    ///  - Empty (or whitespace-only) text always loses. If the app-language text is empty, the first non-empty
    ///    other candidate wins; if all are empty, the app-language candidate is returned.
    ///  - The app-language candidate wins unless another candidate's confidence is at least 1.25x the app
    ///    one AND at least 0.15 higher in absolute terms. Both confidences 0 or missing: app language wins.
    ///  - Veto only: for text of 10 letters or more, an other-language candidate whose text reads as its own
    ///    language with probability < 0.5 (NLLanguageRecognizer, constrained to Polish/English) cannot win.
    ///    Shorter text is too short for the recognizer to judge, so it is not vetoed.
    static func pickTranscript(candidates: [TranscriptCandidate]) -> TranscriptCandidate? {
        guard let app = candidates.first else { return nil }
        let others = candidates.dropFirst().filter { !isBlank($0.text) }
        if isBlank(app.text) { return others.first ?? app }
        let appConfidence = clamp(app.confidence)
        let winners = others.filter { other in
            let confidence = clamp(other.confidence)
            return confidence >= otherLanguageConfidenceRatio * appConfidence
                && confidence - appConfidence >= otherLanguageConfidenceGap
                && !isVetoed(other)
        }
        return winners.max { clamp($0.confidence) < clamp($1.confidence) } ?? app
    }

    private static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func clamp(_ confidence: Double) -> Double { min(max(confidence, 0), 1) }

    private static func isVetoed(_ candidate: TranscriptCandidate) -> Bool {
        guard candidate.text.filter(\.isLetter).count >= languageVetoMinLetters else { return false }
        let language: NLLanguage = candidate.locale.identifier.hasPrefix("pl") ? .polish : .english
        return languageProbability(of: candidate.text, in: language) < 0.5
    }
}

/// Per-recognizer state for one capture session: segment joining, confidence, finished flags.
/// Channel 0 is the app-language recognizer (live partials, error = the capture fails); the optional
/// secondary is dropped silently if it errors, so a refused second task never breaks the session.
struct VoiceMealDualCollector {
    struct Channel {
        let locale: Locale
        var transcript = VoiceMealTranscript()
        var latest = ""
        var finished = false
        var isFinal = false
        fileprivate var committed = (sum: 0.0, count: 0)
        fileprivate var current = (sum: 0.0, count: 0)

        /// Average confidence; 0 when the recognizer reported none (partials carry 0).
        var confidence: Double {
            let sum = committed.sum + current.sum
            let count = committed.count + current.count
            return count > 0 && sum > 0 ? sum / Double(count) : 0
        }

        var hasUsableResult: Bool { isFinal || !latest.isEmpty }
    }

    struct Update: Equatable {
        /// New running transcript of the app-language recognizer (only it feeds the live view).
        var partial: String?
        var droppedSecondary = false
        /// The app-language recognizer ended (final or error).
        var primaryEnded = false
        var primaryFailed = false
    }

    private(set) var primary: Channel
    private(set) var secondary: Channel?

    init(primary: Locale, secondary: Locale?) {
        self.primary = Channel(locale: primary)
        self.secondary = secondary.map { Channel(locale: $0) }
    }

    var allFinished: Bool { primary.finished && (secondary?.finished ?? true) }

    mutating func dropSecondary() { secondary = nil }

    /// `segments`: confidence of each segment of the result's best transcription.
    mutating func apply(
        secondaryChannel: Bool,
        text: String?,
        segmentConfidences: [Float],
        utteranceEnded: Bool,
        isFinal: Bool,
        failed: Bool,
        stopping: Bool = false
    ) -> Update {
        var update = Update()
        if secondaryChannel {
            guard var channel = secondary else { return update }
            if failed, !isFinal {
                if channel.latest.isEmpty {
                    secondary = nil
                    update.droppedSecondary = true
                } else {
                    // An error after Stop must not throw away a candidate that already has text: keep it, finished.
                    // (Before Stop a secondary with text that errors is dropped: the session goes on with one.)
                    if stopping {
                        channel.finished = true
                        secondary = channel
                    } else {
                        secondary = nil
                        update.droppedSecondary = true
                    }
                }
                return update
            }
            Self.absorb(&channel, text: text, segmentConfidences: segmentConfidences, utteranceEnded: utteranceEnded)
            if isFinal { channel.isFinal = true
                channel.finished = true }
            secondary = channel
            return update
        }
        Self.absorb(&primary, text: text, segmentConfidences: segmentConfidences, utteranceEnded: utteranceEnded)
        if let text, !text.isEmpty { update.partial = primary.latest }
        if isFinal || failed {
            primary.finished = true
            primary.isFinal = isFinal
            update.primaryEnded = true
            update.primaryFailed = failed && !isFinal
        }
        return update
    }

    var candidates: [VoiceMeal.TranscriptCandidate] {
        ([primary] + (secondary.map { [$0] } ?? [])).map {
            VoiceMeal.TranscriptCandidate(locale: $0.locale, text: $0.latest, confidence: $0.confidence)
        }
    }

    /// The winning text so far (empty if nothing was recognized).
    var pickedText: String { VoiceMeal.pickTranscript(candidates: candidates)?.text ?? "" }

    /// After Stop, once every recognizer finished: usable result → the winner, otherwise a failure.
    func stopResult() -> Result<String, VoiceMealCaptureError> {
        let usable = primary.hasUsableResult || (secondary?.hasUsableResult ?? false)
        return usable ? .success(pickedText) : .failure(.recognitionFailed)
    }

    private static func absorb(
        _ channel: inout Channel, text: String?, segmentConfidences: [Float], utteranceEnded: Bool
    ) {
        guard let text, !text.isEmpty else { return }
        if !channel.transcript.current.isEmpty,
           VoiceMealTranscript.startsNewSegment(previous: channel.transcript.current, next: text)
        {
            channel.committed.sum += channel.current.sum
            channel.committed.count += channel.current.count
        }
        channel.latest = channel.transcript.update(text, utteranceEnded: utteranceEnded)
        // Partials report 0 for every segment: only real (> 0) confidences count.
        let reported = segmentConfidences.filter { $0 > 0 }
        channel.current = (reported.reduce(0) { $0 + Double($1) }, reported.count)
        if utteranceEnded {
            channel.committed.sum += channel.current.sum
            channel.committed.count += channel.current.count
            channel.current = (0, 0)
        }
    }
}
