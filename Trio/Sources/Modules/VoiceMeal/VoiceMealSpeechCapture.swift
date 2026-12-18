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

/// When a recognizer gives up with "no speech" (kAFAssistantErrorDomain 1110) before it heard anything and
/// before Stop, the capture restarts that recognizer on the running audio instead of failing.
/// Bug 2026-11-19: on device, 1110 arrived 0.4 s after start (2 audio buffers), before the user said a word.
enum VoiceMealNoSpeechRetry {
    static let domain = "kAFAssistantErrorDomain"
    static let code = 1110
    static let maxRestartsPerChannel = 3

    /// Only the app-language recognizer (channel 0) is restarted; the optional second one is dropped instead.
    static func shouldRestart(
        channel: Int, domain: String, code: Int, hasText: Bool, stopping: Bool, restarts: Int
    ) -> Bool {
        channel == 0 && domain == Self.domain && code == Self.code && !hasText && !stopping
            && restarts < maxRestartsPerChannel
    }

    /// Wait before restart N (1-based): 300, 600, 900 ms. An instant restart got 1110 again within 0.15 s.
    static func backoff(restart: Int) -> Duration { .milliseconds(300 * max(restart, 1)) }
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
    /// Starts listening. `onPartial` receives the running transcript of `locale`; `onEnd` fires once if the
    /// capture ends by itself (recognizer error or final result, audio interruption, route/config change).
    /// `alsoLocale`: a second on-device recognizer on the same audio (only with `requireOnDevice`); after Stop
    /// the better transcript of the two is returned. If it cannot run, the capture continues with `locale` only.
    func start(
        locale: Locale,
        alsoLocale: Locale?,
        requireOnDevice: Bool,
        onPartial: @escaping (String) -> Void,
        onEnd: @escaping @MainActor(VoiceMealCaptureEnd) -> Void
    ) throws
    /// Ends the audio and returns the final transcript (may be empty).
    func stop() async throws -> String
    /// Drops everything: tap, engine, audio session, recognition task.
    func cancel()
}

/// The buffers of one tap go to every request in here. Dropping a request takes it out under the lock, and
/// appends run under the same lock, so the audio thread never appends to a request that was just dropped.
private final class VoiceMealRequestSink: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [Int: SFSpeechAudioBufferRecognitionRequest] = [:]
    /// Diagnostics only: how much audio reached the requests and how loud it was (no audio is kept).
    private var bufferCount = 0
    private var peak: Float = 0
    private let started = Date()

    /// "buffers=N peak=X elapsed=Ys" for the log.
    var audioSummary: String {
        lock.lock()
        defer { lock.unlock() }
        return String(format: "buffers=%d peak=%.4f elapsed=%.1fs", bufferCount, peak, Date().timeIntervalSince(started))
    }

    func add(_ request: SFSpeechAudioBufferRecognitionRequest, channel: Int) {
        lock.lock()
        requests[channel] = request
        lock.unlock()
    }

    func remove(channel: Int) -> SFSpeechAudioBufferRecognitionRequest? {
        lock.lock()
        defer { lock.unlock() }
        return requests.removeValue(forKey: channel)
    }

    /// Appends while holding the lock: `remove` (and the cancel after it) cannot interleave with an append.
    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        requests.values.forEach { $0.append(buffer) }
        bufferCount += 1
        if let samples = buffer.floatChannelData?[0] {
            for index in 0 ..< Int(buffer.frameLength) { peak = max(peak, abs(samples[index])) }
        }
        lock.unlock()
    }

    func endAudio() {
        lock.lock()
        let current = Array(requests.values)
        lock.unlock()
        current.forEach { $0.endAudio() }
    }
}

/// AVAudioEngine tap → one or two SFSpeechAudioBufferRecognitionRequests. Audio stays in memory; nothing is written to disk.
@MainActor final class VoiceMealSpeechCapture: VoiceMealSpeechCapturing {
    /// After `endAudio` the recognizers get this long to deliver the final result, then the last partials are used.
    static let finalizeTimeout: Duration = .seconds(4)

    private var engine: AVAudioEngine?
    private var sink: VoiceMealRequestSink?
    /// Channel 0 = app language, channel 1 = the second on-device recognizer.
    private var tasks: [Int: SFSpeechRecognitionTask] = [:]
    private var recognizers: [SFSpeechRecognizer] = []
    private var collector: VoiceMealDualCollector?
    private var gate = VoiceMealSessionGate()
    private var tapInstalled = false
    private var sessionActive = false
    private var stopping = false
    private var onPartial: ((String) -> Void)?
    private var onEnd: (@MainActor(VoiceMealCaptureEnd) -> Void)?
    private var continuation: CheckedContinuation<String, Error>?
    private var timeoutTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var requiresOnDevice = false
    private var restarts: [Int: Int] = [:]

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
        alsoLocale: Locale?,
        requireOnDevice: Bool,
        onPartial: @escaping (String) -> Void,
        onEnd: @escaping @MainActor(VoiceMealCaptureEnd) -> Void
    ) throws {
        cancel()
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw VoiceMealCaptureError.recognizerUnavailable
        }
        // The second recognizer exists only on-device and only if it can run right now; otherwise silently single.
        var second: (recognizer: SFSpeechRecognizer, locale: Locale)?
        if requireOnDevice, let alsoLocale, let other = SFSpeechRecognizer(locale: alsoLocale),
           other.isAvailable, other.supportsOnDeviceRecognition
        {
            second = (other, alsoLocale)
        }
        let token = gate.begin()
        let request = Self.makeRequest(onDevice: requireOnDevice)
        let secondRequest = second.map { _ in Self.makeRequest(onDevice: true) }
        let sink = VoiceMealRequestSink()
        sink.add(request, channel: 0)
        if let secondRequest { sink.add(secondRequest, channel: 1) }
        self.sink = sink
        collector = VoiceMealDualCollector(primary: locale, secondary: second?.locale)
        recognizers = [recognizer] + (second.map { [$0.recognizer] } ?? [])
        self.onPartial = onPartial
        self.onEnd = onEnd
        requiresOnDevice = requireOnDevice
        restarts = [:]
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            sessionActive = true
            let engine = AVAudioEngine()
            self.engine = engine
            let format = engine.inputNode.outputFormat(forBus: 0)
            guard format.sampleRate > 0 else { throw VoiceMealCaptureError.audioUnavailable }
            Self.installTap(on: engine.inputNode, format: format, sink: sink)
            tapInstalled = true
            observers = Self.makeObservers(owner: self, engine: engine, token: token)
            engine.prepare()
            try engine.start()
        } catch {
            cancel()
            throw VoiceMealCaptureError.audioUnavailable
        }
        tasks[0] = recognizer.recognitionTask(
            with: request, resultHandler: Self.resultHandler(owner: self, token: token, channel: 0)
        )
        if let second, let secondRequest {
            // A refused or failing second task reports through its result handler and is dropped there.
            tasks[1] = second.recognizer.recognitionTask(
                with: secondRequest, resultHandler: Self.resultHandler(owner: self, token: token, channel: 1)
            )
        }
    }

    func stop() async throws -> String {
        guard collector != nil, !stopping else { throw VoiceMealCaptureError.notRunning }
        stopping = true
        let token = gate.current
        teardownAudio()
        sink?.endAudio()
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: Self.finalizeTimeout)
            guard !Task.isCancelled, let self else { return }
            self.finish(.success(self.collector?.pickedText ?? ""))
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
        tasks.values.forEach { $0.cancel() }
        if let pending = continuation {
            continuation = nil
            pending.resume(throwing: CancellationError())
        }
        cleanupRecognition()
    }

    // MARK: - Internals

    private func handle(
        token: Int, channel: Int, text: String?, segmentConfidences: [Float],
        utteranceEnded: Bool, isFinal: Bool, failed: Bool, errorDomain: String? = nil, errorCode: Int? = nil,
        attempt: Int = 0
    ) {
        // A restarted channel's old task still reports (its cancel error): only the current attempt counts.
        guard gate.accepts(token), attempt == restarts[channel, default: 0], var collector else { return }
        if failed, !isFinal, let errorDomain, let errorCode {
            let channelText = channel == 1 ? collector.secondary?.latest : collector.primary.latest
            if VoiceMealNoSpeechRetry.shouldRestart(
                channel: channel, domain: errorDomain, code: errorCode, hasText: channelText?.isEmpty == false,
                stopping: stopping, restarts: restarts[channel, default: 0]
            ) {
                // Bug 2026-11-19: with two on-device recognizers both answered 1110 in lockstep, restart after
                // restart. Back to one recognizer before retrying the app-language one.
                if collector.secondary != nil {
                    collector.dropSecondary()
                    self.collector = collector
                    _ = sink?.remove(channel: 1)
                    tasks.removeValue(forKey: 1)?.cancel()
                    debug(.treatments, "VoiceMeal: no speech on the main recognizer, falling back to one recognizer")
                }
                restartPrimary(token: token)
                return
            }
        }
        if failed {
            let route = AVAudioSession.sharedInstance().currentRoute.inputs.map(\.portType.rawValue).joined(separator: ",")
            debug(.treatments, "VoiceMeal: channel \(channel) failed, \(sink?.audioSummary ?? "no sink") input=\(route)")
        }
        let update = collector.apply(
            secondaryChannel: channel == 1, text: text, segmentConfidences: segmentConfidences,
            utteranceEnded: utteranceEnded, isFinal: isFinal, failed: failed, stopping: stopping
        )
        self.collector = collector
        if let partial = update.partial { onPartial?(partial) }
        if update.droppedSecondary {
            // Silent by design: the session goes on with the app-language recognizer. No transcript in the log.
            _ = sink?.remove(channel: 1)
            tasks.removeValue(forKey: 1)?.cancel()
            debug(.treatments, "VoiceMeal: second recognizer dropped, continuing with one")
        }
        if stopping {
            if collector.allFinished {
                finish(collector.stopResult().mapError { $0 as Error })
            }
        } else if update.primaryEnded {
            // Deliberate: an error fails even with a partial. A cut number ("15" -> "1") is worse than no result
            // next to a dosing screen.
            end(update.primaryFailed ? .failed(.recognitionFailed) : .final(collector.pickedText))
        }
    }

    /// New request + task for one channel on the audio that is already running. False when the channel is gone.
    /// Stops the app-language task now and starts a fresh one on the running audio after a short backoff.
    /// A Stop, cancel or newer session during the wait wins: the restart is then skipped.
    private func restartPrimary(token: Int) {
        let attempt = restarts[0, default: 0] + 1
        restarts[0] = attempt
        _ = sink?.remove(channel: 0)
        tasks.removeValue(forKey: 0)?.cancel()
        debug(.treatments, "VoiceMeal: main recognizer heard no speech yet, restart \(attempt)")
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: VoiceMealNoSpeechRetry.backoff(restart: attempt))
            guard let self, self.gate.accepts(token), self.restarts[0] == attempt, !self.stopping,
                  let sink = self.sink, let recognizer = self.recognizers.first else { return }
            let request = Self.makeRequest(onDevice: self.requiresOnDevice)
            sink.add(request, channel: 0)
            self.tasks[0] = recognizer.recognitionTask(
                with: request,
                resultHandler: Self.resultHandler(owner: self, token: token, channel: 0, attempt: attempt)
            )
        }
    }

    private func interrupted(token: Int) {
        guard gate.accepts(token), collector != nil, !stopping else { return }
        end(.failed(.interrupted))
    }

    /// Unsolicited end while listening: audio and recognition are torn down before the flow hears about it.
    private func end(_ result: VoiceMealCaptureEnd) {
        let callback = onEnd
        teardownAudio()
        tasks.values.forEach { $0.cancel() }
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
        tasks.values.forEach { $0.cancel() }
        tasks = [:]
        recognizers = []
        sink = nil
        collector = nil
        onPartial = nil
        onEnd = nil
        stopping = false
    }

    private nonisolated static func makeRequest(onDevice: Bool) -> SFSpeechAudioBufferRecognitionRequest {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = onDevice
        return request
    }

    // The tap, the recognizer callback and the notifications run on other threads: build them outside the main-actor context.
    private nonisolated static func installTap(
        on node: AVAudioInputNode,
        format: AVAudioFormat,
        sink: VoiceMealRequestSink
    ) {
        node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            sink.append(buffer)
        }
    }

    private nonisolated static func resultHandler(
        owner: VoiceMealSpeechCapture,
        token: Int,
        channel: Int,
        attempt: Int = 0
    ) -> (SFSpeechRecognitionResult?, Error?) -> Void {
        { [weak owner] result, error in
            let text = result?.bestTranscription.formattedString
            let confidences = result?.bestTranscription.segments.map(\.confidence) ?? []
            let isFinal = result?.isFinal ?? false
            // Set on the last result of an utterance: after a pause the recognizer starts a new segment.
            let utteranceEnded = result?.speechRecognitionMetadata != nil
            let failed = error != nil
            let errorDomain = (error as NSError?)?.domain
            let errorCode = (error as NSError?)?.code
            if let error {
                // Domain and code only, never the transcript: tells a transient daemon refusal from a real failure.
                let ns = error as NSError
                debug(
                    .treatments,
                    "VoiceMeal: recognizer channel \(channel) error \(ns.domain) \(ns.code) final=\(isFinal) hasText=\(text?.isEmpty == false)"
                )
            }
            Task { @MainActor in
                owner?.handle(
                    token: token, channel: channel, text: text, segmentConfidences: confidences,
                    utteranceEnded: utteranceEnded, isFinal: isFinal, failed: failed,
                    errorDomain: errorDomain, errorCode: errorCode, attempt: attempt
                )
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
