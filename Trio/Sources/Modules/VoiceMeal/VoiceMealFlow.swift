import Foundation
import Observation

extension VoiceMeal {
    /// "pl-PL" when the first preferred language is Polish, otherwise "en-US".
    static func recognitionLocale(preferredLanguages: [String]) -> Locale {
        let first = preferredLanguages.first?.lowercased() ?? ""
        return Locale(identifier: first.hasPrefix("pl") ? "pl-PL" : "en-US")
    }

    enum RecognitionPlan: Equatable {
        /// Audio never leaves the phone.
        case onDevice
        /// Apple's servers, with the user's earlier consent.
        case server
        /// Server recognition is the only option and the user has not agreed (yet).
        case askConsent
    }

    /// On-device whenever supported. Otherwise server only after an explicit Allow; a stored Cancel or no answer asks again.
    static func recognitionPlan(supportsOnDevice: Bool, storedConsent: Bool?) -> RecognitionPlan {
        if supportsOnDevice { return .onDevice }
        return storedConsent == true ? .server : .askConsent
    }

    static let serverRecognitionConsentKey = "VoiceMeal.serverRecognitionConsent"

    /// The single place the app picks its nutrition lookup: cache, then Open Food Facts, then an LLM estimate.
    static func makeNutritionLookup() -> any NutritionLookup {
        VoiceMealNutritionLookupChain(
            cache: VoiceMealNutritionCache.shared,
            off: VoiceMealOpenFoodFactsLookup(),
            llm: VoiceMealOpenAINutritionEstimator()
        )
    }
}

/// Drives the sheet: permissions → listening → transcript → review. Touches the meal fields only through `use(on:)`.
@MainActor @Observable final class VoiceMealFlow {
    enum Phase: Equatable {
        case idle
        case requestingAccess
        case needsConsent
        case listening
        case transcribing
        case review
        case message(String, offersSettings: Bool)
        case closed
    }

    static let maxDuration: Duration = .seconds(60)

    private(set) var phase: Phase = .idle
    private(set) var partialTranscript = ""
    let review: VoiceMealReviewModel

    @ObservationIgnored private let capture: any VoiceMealSpeechCapturing
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let preferredLanguages: [String]
    @ObservationIgnored private let maxDuration: Duration
    @ObservationIgnored private let sleep: @Sendable(Duration) async throws -> Void
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var capTask: Task<Void, Never>?
    @ObservationIgnored private var analysisTask: Task<Void, Never>?
    @ObservationIgnored private var pendingLocale: Locale?
    /// The spoken words of this meal, kept so a photo can be added to them later.
    @ObservationIgnored private var transcript: String?

    init(
        capture: any VoiceMealSpeechCapturing,
        review: VoiceMealReviewModel,
        defaults: UserDefaults = .standard,
        preferredLanguages: [String] = Locale.preferredLanguages,
        maxDuration: Duration = VoiceMealFlow.maxDuration,
        sleep: @escaping @Sendable(Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.capture = capture
        self.review = review
        self.defaults = defaults
        self.preferredLanguages = preferredLanguages
        self.maxDuration = maxDuration
        self.sleep = sleep
    }

    static func live() -> VoiceMealFlow {
        VoiceMealFlow(
            capture: VoiceMealSpeechCapture(),
            review: VoiceMealReviewModel(parser: OpenAIMealParser(), lookup: VoiceMeal.makeNutritionLookup())
        )
    }

    /// What a sheet presentation starts once it is on screen.
    enum Start {
        case voice
        case photo(Data)
    }

    /// Called when the sheet appears, never from the button: a sheet that bounces while a picker is still
    /// dismissing would otherwise cancel a flow that was already running. Both entries guard on `.idle`,
    /// so one appearance starts at most once, and a re-appearance after a cancel starts again.
    func start(_ start: Start) async {
        switch start {
        case .voice: await begin()
        case let .photo(jpeg): beginPhotoOnly(jpeg)
        }
    }

    func begin() async {
        guard phase == .idle else { return }
        generation += 1
        let mine = generation
        phase = .requestingAccess
        partialTranscript = ""
        let access = await capture.requestAccess()
        guard mine == generation, phase == .requestingAccess else { return }
        guard access == .granted else {
            phase = .message(
                "Trio needs microphone and speech recognition access. Turn them on in iOS Settings > Trio.",
                offersSettings: true
            )
            return
        }
        let locale = VoiceMeal.recognitionLocale(preferredLanguages: preferredLanguages)
        // Before any consent question: no point asking about servers for a recognizer that cannot run.
        guard capture.isRecognizerAvailable(for: locale) else {
            phase = .message(Self.message(for: VoiceMealCaptureError.recognizerUnavailable), offersSettings: false)
            return
        }
        let stored = defaults.object(forKey: VoiceMeal.serverRecognitionConsentKey) as? Bool
        let plan = VoiceMeal.recognitionPlan(
            supportsOnDevice: capture.supportsOnDeviceRecognition(for: locale),
            storedConsent: stored
        )
        switch plan {
        case .onDevice:
            // Polish and English are detected automatically: a second on-device recognizer, no server involved.
            let also = VoiceMeal.secondaryRecognitionLocale(
                appLocale: locale,
                isAvailable: { capture.isRecognizerAvailable(for: $0) },
                supportsOnDevice: { capture.supportsOnDeviceRecognition(for: $0) }
            )
            startListening(locale: locale, alsoLocale: also, requireOnDevice: true)
        case .server: startListening(locale: locale, alsoLocale: nil, requireOnDevice: false)
        case .askConsent:
            pendingLocale = locale
            phase = .needsConsent
        }
    }

    /// Answer to the one-time "Apple's servers will process the audio" alert. Cancel records nothing.
    /// Allow is stored only once recording has actually started.
    func answerConsent(allow: Bool) {
        guard phase == .needsConsent, let locale = pendingLocale else { return }
        pendingLocale = nil
        if allow {
            if startListening(locale: locale, alsoLocale: nil, requireOnDevice: false) {
                defaults.set(true, forKey: VoiceMeal.serverRecognitionConsentKey)
            }
        } else {
            defaults.set(false, forKey: VoiceMeal.serverRecognitionConsentKey)
            phase = .closed
        }
    }

    /// The user pressed Stop: ends the audio, takes the final transcript, runs the review.
    func stop() async {
        guard phase == .listening else { return }
        capTask?.cancel()
        capTask = nil
        await finishRecording()
    }

    /// Sheet dismissed or Cancel: everything torn down, back to idle.
    func cancel() {
        generation += 1
        capTask?.cancel()
        capTask = nil
        analysisTask?.cancel()
        analysisTask = nil
        pendingLocale = nil
        transcript = nil
        capture.cancel()
        partialTranscript = ""
        phase = .idle
    }

    /// Photo-only entry: straight into review with just the prepared JPEG. No microphone, no speech permission.
    /// Only from idle, so a second call on a running flow does nothing.
    func beginPhotoOnly(_ jpeg: Data) {
        guard phase == .idle else { return }
        generation += 1
        phase = .review
        transcript = nil
        let review = review
        analysisTask?.cancel()
        analysisTask = Task { await review.analyse(VoiceMealInput(transcript: nil, imageJPEG: jpeg)) }
    }

    /// Re-analyses the same transcript (nil for a photo-only meal) together with a prepared JPEG in one parser call.
    /// Spoken amounts win (prompt). A failure takes the usual failed/no-rows path; the meal fields are not touched.
    func addPhoto(_ jpeg: Data) {
        guard phase == .review, review.canAddPhoto else { return }
        let transcript = transcript
        let review = review
        analysisTask?.cancel()
        // Built before `analyse` clears the rows: the user's edited and removed rows travel with the photo.
        let input = review.inputAddingPhoto(jpeg, transcript: transcript)
        analysisTask = Task { await review.analyse(input) }
    }

    /// Fills the meal fields from the reviewed rows. Never saves or boluses.
    @discardableResult func use(on target: VoiceMealFillTarget) -> Bool {
        guard phase == .review, review.use(on: target) else { return false }
        phase = .closed
        return true
    }

    // MARK: - Internals

    /// Shared by Stop and the time cap. Never touches `capTask`, so the cap cannot cancel itself.
    /// If the capture already ended by itself, `captureEnded` has moved the phase and this returns.
    private func finishRecording() async {
        guard phase == .listening else { return }
        phase = .transcribing
        let mine = generation
        do {
            let transcript = try await capture.stop()
            guard mine == generation else { return }
            await beginReview(transcript: transcript)?.value
        } catch {
            guard mine == generation else { return }
            phase = .message(Self.message(for: error), offersSettings: false)
        }
    }

    /// Synchronous: sets the phase and starts the analysis task. Only the analysis itself is async.
    private func beginReview(transcript: String) -> Task<Void, Never>? {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            phase = .message("I did not catch anything. Try again and speak close to the phone.", offersSettings: false)
            return nil
        }
        phase = .review
        self.transcript = trimmed
        let review = review
        let task = Task { await review.analyse(VoiceMealInput(transcript: trimmed)) }
        analysisTask = task
        return task
    }

    /// The capture ended on its own while listening: recognizer error, final result, interruption.
    /// Runs synchronously on the main actor, so a Stop or cap in the same turn already sees the new phase.
    private func captureEnded(_ end: VoiceMealCaptureEnd, generation mine: Int) {
        guard mine == generation, phase == .listening else { return }
        capTask?.cancel()
        capTask = nil
        switch end {
        case let .failed(error):
            capture.cancel()
            phase = .message(Self.message(for: error), offersSettings: false)
        case let .final(text):
            phase = .transcribing
            _ = beginReview(transcript: text)
        }
    }

    @discardableResult private func startListening(locale: Locale, alsoLocale: Locale?, requireOnDevice: Bool) -> Bool {
        let mine = generation
        do {
            try capture.start(
                locale: locale,
                alsoLocale: alsoLocale,
                requireOnDevice: requireOnDevice,
                onPartial: { [weak self] text in
                    guard let self, self.generation == mine, self.phase == .listening else { return }
                    self.partialTranscript = text
                },
                onEnd: { [weak self] end in
                    self?.captureEnded(end, generation: mine)
                }
            )
        } catch {
            phase = .message(Self.message(for: error), offersSettings: false)
            return false
        }
        phase = .listening
        capTask = Task { [weak self, maxDuration, sleep] in
            try? await sleep(maxDuration)
            guard !Task.isCancelled, let self, self.generation == mine else { return }
            await self.finishRecording()
        }
        return true
    }

    private static func message(for error: Error) -> String {
        let detail = (error as? LocalizedError)?.errorDescription ?? "Speech recognition failed."
        return "\(detail) Nothing was changed."
    }
}
