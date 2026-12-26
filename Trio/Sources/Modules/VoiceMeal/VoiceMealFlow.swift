import Foundation
import Observation

extension VoiceMeal {
    /// The single place the app picks its nutrition lookup: cache, then Open Food Facts, then an LLM estimate.
    static func makeNutritionLookup() -> any NutritionLookup {
        VoiceMealNutritionLookupChain(
            cache: VoiceMealNutritionCache.shared,
            off: VoiceMealOpenFoodFactsLookup(),
            llm: VoiceMealOpenAINutritionEstimator()
        )
    }
}

/// Drives the sheet: compose (text, dictation, photo) ⇄ review. Nothing reaches the parser before `analyse()`.
/// Touches the meal fields only through `use(on:)`.
@MainActor @Observable final class VoiceMealFlow {
    enum Phase: Equatable {
        case idle
        case compose
        case review
        case closed
    }

    enum Dictation: Equatable {
        case off
        case starting
        case recording
        case transcribing
    }

    /// Why the last dictation added nothing. Shown on the compose screen; text and photo stay.
    struct Notice: Equatable {
        let text: String
        var offersSettings = false
    }

    static let maxDuration: Duration = .seconds(60)

    private(set) var phase: Phase = .idle
    private(set) var dictation: Dictation = .off
    private(set) var notice: Notice?
    /// What the user typed and dictated. Editable at any time, also while a dictation is running.
    var text = ""
    private(set) var photo: Data?
    /// A picked photo is still loading (iCloud can take seconds). Analysing now would leave it out.
    var isLoadingPhoto = false
    let review: VoiceMealReviewModel

    @ObservationIgnored private let recorder: any VoiceMealRecording
    @ObservationIgnored private let transcriber: any VoiceMealTranscribing
    @ObservationIgnored private let maxDuration: Duration
    @ObservationIgnored private let sleep: @Sendable(Duration) async throws -> Void
    /// Bumped by every dictation, interruption and cancel, so late answers of an older one are dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var capTask: Task<Void, Never>?
    @ObservationIgnored private var dictationTask: Task<Void, Never>?
    @ObservationIgnored private var analysisTask: Task<Void, Never>?

    init(
        recorder: any VoiceMealRecording,
        transcriber: any VoiceMealTranscribing,
        review: VoiceMealReviewModel,
        maxDuration: Duration = VoiceMealFlow.maxDuration,
        sleep: @escaping @Sendable(Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.recorder = recorder
        self.transcriber = transcriber
        self.review = review
        self.maxDuration = maxDuration
        self.sleep = sleep
    }

    static func live() -> VoiceMealFlow {
        VoiceMealFlow(
            recorder: VoiceMealRecorder(),
            transcriber: OpenAITranscriber(),
            review: VoiceMealReviewModel(parser: OpenAIMealParser(), lookup: VoiceMeal.makeNutritionLookup())
        )
    }

    /// The meal as it stands on the compose screen. Blank text counts as none (photo-only meal).
    private var input: VoiceMealInput {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return VoiceMealInput(transcript: trimmed.isEmpty ? nil : trimmed, imageJPEG: photo)
    }

    var canAnalyse: Bool { dictation == .off && !isLoadingPhoto && !input.isEmpty }
    /// Something would be lost if the sheet went away by an accidental swipe.
    var hasContent: Bool { dictation != .off || !input.isEmpty }

    /// Called when the sheet appears, never from the button: a sheet that bounces while a picker is still
    /// dismissing would otherwise cancel a flow that was already open. The `.idle` guard opens it once per
    /// appearance, and a re-appearance after a cancel opens it again.
    func open(photo: Data?) {
        guard phase == .idle else { return }
        self.photo = photo
        phase = .compose
    }

    // MARK: - Dictation

    func startDictation() async {
        guard phase == .compose, dictation == .off else { return }
        generation += 1
        let mine = generation
        notice = nil
        dictation = .starting
        let granted = await recorder.requestAccess()
        guard mine == generation else { return }
        guard granted else {
            dictation = .off
            notice = Notice(
                text: String(localized: "Trio needs microphone access. Turn it on in iOS Settings > Trio."),
                offersSettings: true
            )
            return
        }
        do {
            try await recorder.start { [weak self] in self?.interrupted(generation: mine) }
        } catch {
            guard mine == generation else { return }
            fail(error)
            return
        }
        // A cancel during the start has already been queued behind it and stops the recorder.
        guard mine == generation else { return }
        dictation = .recording
        capTask = Task { [weak self, maxDuration, sleep] in
            try? await sleep(maxDuration)
            guard !Task.isCancelled, let self, self.generation == mine else { return }
            await self.finishDictation()
        }
    }

    /// The user pressed Stop: ends the recording, sends it off and appends the words to the text.
    func stopDictation() async {
        guard dictation == .recording else { return }
        capTask?.cancel()
        await finishDictation()
    }

    /// Shared by Stop and the time cap. Never touches `capTask`, so the cap cannot cancel itself.
    private func finishDictation() async {
        guard dictation == .recording else { return }
        dictation = .transcribing
        let mine = generation
        let task = Task {
            do {
                let audio = try await recorder.stop()
                guard mine == generation else { return }
                let spoken = try await transcriber.transcribe(audio).trimmingCharacters(in: .whitespacesAndNewlines)
                guard mine == generation else { return }
                guard !spoken.isEmpty else { throw VoiceMealDictationError.nothingHeard }
                dictation = .off
                text = text.isEmpty || text.last?.isWhitespace == true ? text + spoken : "\(text) \(spoken)"
            } catch {
                guard mine == generation else { return }
                fail(error)
            }
        }
        dictationTask = task
        await task.value
    }

    /// A call or another app took the audio. After Stop this is too late to matter: `stop()` reports by itself.
    private func interrupted(generation mine: Int) {
        guard mine == generation, dictation == .starting || dictation == .recording else { return }
        generation += 1
        capTask?.cancel()
        fail(VoiceMealDictationError.interrupted)
    }

    private func fail(_ error: Error) {
        dictation = .off
        // Network errors get the generic text; only our own errors are known to carry nothing private.
        let known = error as? VoiceMealDictationError ?? .invalidResponse
        notice = Notice(text: known.localizedDescription)
    }

    // MARK: - Photo

    /// On the compose screen the photo waits for `analyse()`. In the review it re-analyses the meal at once.
    func addPhoto(_ jpeg: Data) {
        switch phase {
        case .compose:
            photo = jpeg
        case .review where review.canAddPhoto:
            photo = jpeg
            runAnalysis()
        default: break
        }
    }

    func removePhoto() {
        guard phase == .compose else { return }
        photo = nil
        // An analysed photo taken away means another meal, also when a new photo follows before the next analysis.
        if review.usesPhoto { review.reset() }
    }

    // MARK: - Review

    func analyse() {
        guard phase == .compose, canAnalyse else { return }
        notice = nil
        phase = .review
        runAnalysis()
    }

    /// Back to the compose screen with text and photo as they are. A running analysis is stopped.
    func back() {
        guard phase == .review else { return }
        analysisTask?.cancel()
        phase = .compose
    }

    /// The user's edits of the rows survive as long as they still describe the same meal: same words, and no photo
    /// taken away. The words are the truth, so new words start a fresh review.
    private func runAnalysis() {
        var next = input
        if let last = review.input, last.transcript == next.transcript, last.imageJPEG == nil || next.imageJPEG != nil {
            if last.imageJPEG == next.imageJPEG, review.phase == .ready { return }
            // Built before `analyse` clears the rows: the edited and removed rows travel with the input.
            next.corrections = review.correctionsLine()
        } else {
            review.reset()
        }
        analysisTask?.cancel()
        analysisTask = Task { [review, next] in await review.analyse(next) }
    }

    /// Fills the meal fields from the reviewed rows. Never saves or boluses.
    @discardableResult func use(on target: VoiceMealFillTarget) -> Bool {
        guard phase == .review, review.use(on: target) else { return false }
        phase = .closed
        return true
    }

    /// Sheet dismissed or Cancel: everything torn down, back to idle.
    func cancel() {
        generation += 1
        capTask?.cancel()
        dictationTask?.cancel()
        analysisTask?.cancel()
        recorder.cancel()
        review.reset()
        dictation = .off
        notice = nil
        text = ""
        photo = nil
        isLoadingPhoto = false
        phase = .idle
    }
}
