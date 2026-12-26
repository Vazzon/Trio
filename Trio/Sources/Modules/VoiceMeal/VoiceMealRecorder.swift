import AVFoundation
import Foundation

/// Why a dictation gave no text. Never contains the API key, the transcript or the audio.
enum VoiceMealDictationError: Error, Equatable, LocalizedError {
    case audioUnavailable
    case interrupted
    case nothingHeard
    case missingAPIKey
    case http(status: Int)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .audioUnavailable: return String(localized: "The microphone could not be started.")
        case .interrupted: return String(localized: "The recording was interrupted. Please dictate again.")
        case .nothingHeard: return String(localized: "No speech was heard. Try again and speak close to the phone.")
        case .missingAPIKey: return String(localized: "This build has no OpenAI key.")
        case let .http(status): return String(localized: "The recording could not be turned into text (HTTP \(status)).")
        case .invalidResponse: return String(localized: "The recording could not be turned into text.")
        }
    }
}

/// Seam between the flow and the microphone, so the flow is testable with a fake.
@MainActor protocol VoiceMealRecording: AnyObject {
    /// Microphone permission. May show the system prompt.
    func requestAccess() async -> Bool
    /// `onInterrupted` fires at most once, when a call or another app takes the audio. The recording is gone by then.
    func start(onInterrupted: @escaping @MainActor() -> Void) async throws
    /// Ends the recording and returns the m4a. The file is already deleted.
    func stop() async throws -> Data
    /// Drops the recording. Wins over a `start` that is still running.
    func cancel()
}

/// AVAudioRecorder → short m4a in the temporary folder, deleted as soon as the recording ends.
@MainActor final class VoiceMealRecorder: VoiceMealRecording {
    private let session = VoiceMealRecordingSession()

    func requestAccess() async -> Bool { await AVAudioApplication.requestRecordPermission() }

    func start(onInterrupted: @escaping @MainActor() -> Void) async throws {
        try await session.run { try $0.start(onInterrupted: onInterrupted) }
    }

    func stop() async throws -> Data { try await session.run { try $0.stop() } }

    func cancel() { session.cancel() }
}

/// Everything here runs on `queue`: audio session calls can block for seconds and must stay off the main thread.
private final class VoiceMealRecordingSession: @unchecked Sendable {
    /// One queue for all recorders, so a closed sheet releases the audio session before the next one takes it,
    /// and a cancel sent after a start always runs after it.
    private static let queue = DispatchQueue(label: "VoiceMeal.recorder", qos: .userInitiated)

    private var recorder: AVAudioRecorder?
    private var startedAt: Date?
    private var observers: [NSObjectProtocol] = []

    /// On the main actor like `cancel`, so both reach the queue in the order they were called.
    @MainActor func run<T>(_ work: @escaping @Sendable(VoiceMealRecordingSession) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            Self.queue.async { continuation.resume(with: Result { try work(self) }) }
        }
    }

    func cancel() { Self.queue.async { self.tearDown() } }

    func start(onInterrupted: @escaping @MainActor() -> Void) throws {
        tearDown()
        do {
            let url = try VoiceMealRecordingFile.fresh()
            let audio = AVAudioSession.sharedInstance()
            // Not `.record`: that silences a glucose alarm that is sounding, and recording mutes vibration by default.
            try audio.setCategory(
                .playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP]
            )
            try audio.setAllowHapticsAndSystemSoundsDuringRecording(true)
            try audio.setActive(true)
            let recorder = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 16000,
                AVNumberOfChannelsKey: 1
            ])
            self.recorder = recorder
            let end: @Sendable() -> Void = { [weak self, weak recorder] in
                Self.queue.async {
                    guard let self, let recorder, self.recorder === recorder else { return }
                    self.tearDown()
                    Task { @MainActor in onInterrupted() }
                }
            }
            let center = Foundation.NotificationCenter.default
            observers = [
                center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { note in
                    let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                    guard raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) == .began else { return }
                    end()
                },
                // A glucose alarm that starts now takes the session without an interruption notification.
                center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { _ in
                    Self.queue.async { if !Self.ownsSession { end() } }
                }
            ]
            guard recorder.record() else { throw VoiceMealDictationError.audioUnavailable }
            startedAt = Date()
        } catch {
            tearDown()
            throw VoiceMealDictationError.audioUnavailable
        }
    }

    func stop() throws -> Data {
        defer { tearDown() }
        // The system or an alarm ended it. A cut-off sentence could carry a wrong amount.
        guard let recorder, let startedAt, recorder.isRecording, Self.ownsSession,
              !VoiceMealRecordingFile.isCutOff(recorded: recorder.currentTime, elapsed: Date().timeIntervalSince(startedAt))
        else { throw VoiceMealDictationError.interrupted }
        recorder.stop()
        return try Data(contentsOf: recorder.url)
    }

    /// Nobody else in the app uses this category; the alarm and the sound preview switch to `.playback`.
    private static var ownsSession: Bool { AVAudioSession.sharedInstance().category == .playAndRecord }

    /// Recorder stopped, file deleted, audio session handed back. Safe to call repeatedly.
    private func tearDown() {
        observers.forEach(Foundation.NotificationCenter.default.removeObserver)
        observers = []
        if let recorder {
            recorder.stop()
            try? FileManager.default.removeItem(at: recorder.url)
        }
        recorder = nil
        // Back to the alarm's category, never deactivated: that would silence an alarm sounding right now.
        // The session stays mixable, so other apps' audio is not held up by it.
        if Self.ownsSession {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: .mixWithOthers)
        }
    }
}

enum VoiceMealRecordingFile {
    static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceMeal", isDirectory: true)

    /// Clearly less audio than time passed: an alarm that was already sounding deactivates the session when it
    /// ends, and nothing else reports that. Two seconds leave room for a slow microphone start.
    static func isCutOff(recorded: TimeInterval, elapsed: TimeInterval) -> Bool { elapsed - recorded > 2 }

    /// A new file name in an emptied folder: a recording left behind by a crash goes away here.
    static func fresh(in folder: URL = folder) throws -> URL {
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("\(UUID().uuidString).m4a")
    }
}
