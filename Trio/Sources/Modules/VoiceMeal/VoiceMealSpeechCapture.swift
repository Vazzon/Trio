import AVFoundation
import Foundation
import Speech

enum VoiceMealCaptureAccess: Equatable {
    case granted
    case denied
}

enum VoiceMealCaptureError: Error, Equatable, LocalizedError {
    case recognizerUnavailable
    case audioUnavailable
    case recognitionFailed
    case interrupted
    case notRunning

    var errorDescription: String? {
        switch self {
        case .recognizerUnavailable: return "Speech recognition is not available for this language right now."
        case .audioUnavailable: return "The microphone could not be started."
        case .recognitionFailed: return "Speech recognition failed."
        case .interrupted: return "The recording was interrupted."
        case .notRunning: return "Nothing is being recorded."
        }
    }
}

/// The capture ended without the user pressing Stop. Audio is already torn down when this arrives.
enum VoiceMealCaptureEnd: Equatable {
    case final(String)
    case failed(VoiceMealCaptureError)
}

/// Ties recognition callbacks to the session that started them; callbacks from older sessions are dropped.
struct VoiceMealSessionGate {
    private(set) var current = 0

    mutating func begin() -> Int {
        current += 1
        return current
    }

    mutating func invalidate() { current += 1 }

    func accepts(_ token: Int) -> Bool { token == current }
}

/// Seam between the flow and Apple's speech stack, so the flow is testable with a fake.
@MainActor protocol VoiceMealSpeechCapturing: AnyObject {
    /// Speech authorization + microphone permission. May show the system prompts.
    func requestAccess() async -> VoiceMealCaptureAccess
    /// A recognizer exists for the locale and is available right now (checked before any consent question).
    func isRecognizerAvailable(for locale: Locale) -> Bool
    func supportsOnDeviceRecognition(for locale: Locale) -> Bool
    /// Starts listening. `onPartial` receives the running transcript; `onEnd` fires once if the capture
    /// ends by itself (recognizer error or final result, audio interruption, route/config change).
    func start(
        locale: Locale,
        requireOnDevice: Bool,
        onPartial: @escaping (String) -> Void,
        onEnd: @escaping @MainActor(VoiceMealCaptureEnd) -> Void
    ) throws
    /// Ends the audio and returns the final transcript (may be empty).
    func stop() async throws -> String
    /// Drops everything: tap, engine, audio session, recognition task.
    func cancel()
}

/// AVAudioEngine tap → SFSpeechAudioBufferRecognitionRequest. Audio stays in memory; nothing is written to disk.
@MainActor final class VoiceMealSpeechCapture: VoiceMealSpeechCapturing {
    /// After `endAudio` the recognizer gets this long to deliver the final result, then the last partial is used.
    static let finalizeTimeout: Duration = .seconds(4)

    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var gate = VoiceMealSessionGate()
    private var tapInstalled = false
    private var sessionActive = false
    private var stopping = false
    private var latest = ""
    private var transcript = VoiceMealTranscript()
    private var onPartial: ((String) -> Void)?
    private var onEnd: (@MainActor(VoiceMealCaptureEnd) -> Void)?
    private var continuation: CheckedContinuation<String, Error>?
    private var timeoutTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    func requestAccess() async -> VoiceMealCaptureAccess {
        guard await Self.speechAuthorized() else { return .denied }
        return await AVAudioApplication.requestRecordPermission() ? .granted : .denied
    }

    func isRecognizerAvailable(for locale: Locale) -> Bool {
        SFSpeechRecognizer(locale: locale)?.isAvailable ?? false
    }

    func supportsOnDeviceRecognition(for locale: Locale) -> Bool {
        SFSpeechRecognizer(locale: locale)?.supportsOnDeviceRecognition ?? false
    }

    func start(
        locale: Locale,
        requireOnDevice: Bool,
        onPartial: @escaping (String) -> Void,
        onEnd: @escaping @MainActor(VoiceMealCaptureEnd) -> Void
    ) throws {
        cancel()
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw VoiceMealCaptureError.recognizerUnavailable
        }
        let token = gate.begin()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = requireOnDevice
        self.request = request
        self.onPartial = onPartial
        self.onEnd = onEnd
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            sessionActive = true
            let engine = AVAudioEngine()
            self.engine = engine
            let format = engine.inputNode.outputFormat(forBus: 0)
            guard format.sampleRate > 0 else { throw VoiceMealCaptureError.audioUnavailable }
            Self.installTap(on: engine.inputNode, format: format, request: request)
            tapInstalled = true
            observers = Self.makeObservers(owner: self, engine: engine, token: token)
            engine.prepare()
            try engine.start()
        } catch {
            cancel()
            throw VoiceMealCaptureError.audioUnavailable
        }
        task = recognizer.recognitionTask(with: request, resultHandler: Self.resultHandler(owner: self, token: token))
    }

    func stop() async throws -> String {
        guard task != nil, !stopping else { throw VoiceMealCaptureError.notRunning }
        stopping = true
        let token = gate.current
        teardownAudio()
        request?.endAudio()
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: Self.finalizeTimeout)
            guard !Task.isCancelled, let self else { return }
            self.finish(.success(self.latest))
        }
        do {
            let text = try await withCheckedThrowingContinuation { continuation = $0 }
            // A newer session may have started while this stop was suspended: never clean up its state.
            if gate.accepts(token) { cleanupRecognition() }
            return text
        } catch {
            if gate.accepts(token) { cleanupRecognition() }
            throw error
        }
    }

    func cancel() {
        teardownAudio()
        task?.cancel()
        if let pending = continuation {
            continuation = nil
            pending.resume(throwing: CancellationError())
        }
        cleanupRecognition()
    }

    // MARK: - Internals

    private func handle(token: Int, text: String?, utteranceEnded: Bool, isFinal: Bool, failed: Bool) {
        guard gate.accepts(token), task != nil else { return }
        if let text, !text.isEmpty {
            latest = transcript.update(text, utteranceEnded: utteranceEnded)
            onPartial?(latest)
        }
        guard isFinal || failed else { return }
        if stopping {
            finish(isFinal || !latest.isEmpty ? .success(latest) : .failure(VoiceMealCaptureError.recognitionFailed))
        } else {
            // Deliberate: an error fails even with a partial. A cut number ("15" -> "1") is worse than no result
            // next to a dosing screen.
            end(isFinal ? .final(latest) : .failed(.recognitionFailed))
        }
    }

    private func interrupted(token: Int) {
        guard gate.accepts(token), task != nil, !stopping else { return }
        end(.failed(.interrupted))
    }

    /// Unsolicited end while listening: audio and recognition are torn down before the flow hears about it.
    private func end(_ result: VoiceMealCaptureEnd) {
        let callback = onEnd
        teardownAudio()
        task?.cancel()
        cleanupRecognition()
        callback?(result)
    }

    private func finish(_ result: Result<String, Error>) {
        guard let pending = continuation else { return }
        continuation = nil
        pending.resume(with: result)
    }

    /// Tap off, engine stopped, audio session released, observers gone. Safe to call repeatedly.
    private func teardownAudio() {
        observers.forEach(Foundation.NotificationCenter.default.removeObserver)
        observers = []
        if let engine {
            if tapInstalled { engine.inputNode.removeTap(onBus: 0) }
            engine.stop()
        }
        engine = nil
        tapInstalled = false
        if sessionActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            sessionActive = false
        }
    }

    private func cleanupRecognition() {
        gate.invalidate()
        timeoutTask?.cancel()
        timeoutTask = nil
        task = nil
        request = nil
        onPartial = nil
        onEnd = nil
        stopping = false
        latest = ""
        transcript = VoiceMealTranscript()
    }

    // The tap, the recognizer callback and the notifications run on other threads: build them outside the main-actor context.
    private nonisolated static func installTap(
        on node: AVAudioInputNode,
        format: AVAudioFormat,
        request: SFSpeechAudioBufferRecognitionRequest
    ) {
        node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
    }

    private nonisolated static func resultHandler(
        owner: VoiceMealSpeechCapture,
        token: Int
    ) -> (SFSpeechRecognitionResult?, Error?) -> Void {
        { [weak owner] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            // Set on the last result of an utterance: after a pause the recognizer starts a new segment.
            let utteranceEnded = result?.speechRecognitionMetadata != nil
            let failed = error != nil
            Task { @MainActor in
                owner?.handle(token: token, text: text, utteranceEnded: utteranceEnded, isFinal: isFinal, failed: failed)
            }
        }
    }

    private nonisolated static func makeObservers(
        owner: VoiceMealSpeechCapture,
        engine: AVAudioEngine,
        token: Int
    ) -> [NSObjectProtocol] {
        let center = Foundation.NotificationCenter.default
        let session = center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak owner] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) == .began else { return }
            Task { @MainActor in owner?.interrupted(token: token) }
        }
        let config = center.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak owner] _ in
            Task { @MainActor in owner?.interrupted(token: token) }
        }
        return [session, config]
    }

    private nonisolated static func speechAuthorized() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
        }
    }
}

/// Joins recognizer segments. After a pause `bestTranscription` restarts with only the new words
/// (bug 2026-11-10: the second sentence overwrote the first). Finished segments are kept and the
/// running one is appended.
struct VoiceMealTranscript: Equatable {
    private(set) var committed = ""
    private(set) var current = ""
    /// The segment just committed: a recognizer may repeat it as the next (final) result.
    private var lastSegment = ""

    var text: String { [committed, current].filter { !$0.isEmpty }.joined(separator: " ") }

    /// `utteranceEnded`: the recognizer marked this result as the end of a segment.
    /// Without that mark, a shorter result that starts with a different word is a new segment too.
    mutating func update(_ newText: String, utteranceEnded: Bool) -> String {
        if current.isEmpty, newText == lastSegment { return text }
        if !current.isEmpty, Self.startsNewSegment(previous: current, next: newText) {
            committed = text
        }
        current = newText
        let full = text
        if utteranceEnded {
            committed = full
            lastSegment = newText
            current = ""
        }
        return full
    }

    static func startsNewSegment(previous: String, next: String) -> Bool {
        guard next.count < previous.count else { return false }
        return firstWord(previous) != firstWord(next)
    }

    private static func firstWord(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).first
            .map { $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) } ?? ""
    }
}
