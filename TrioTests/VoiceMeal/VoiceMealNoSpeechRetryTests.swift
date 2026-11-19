import Testing
@testable import Trio

@Suite("Voice meal: early no-speech restarts the recognizer") struct VoiceMealNoSpeechRetryTests {
    private let domain = VoiceMealNoSpeechRetry.domain
    private let code = VoiceMealNoSpeechRetry.code

    @Test("1110 before any text and before Stop restarts") func restartsEarlyNoSpeech() {
        #expect(
            VoiceMealNoSpeechRetry
                .shouldRestart(channel: 0, domain: domain, code: code, hasText: false, stopping: false, restarts: 0)
        )
    }

    @Test("Restarts stop after the cap") func capped() {
        let cap = VoiceMealNoSpeechRetry.maxRestartsPerChannel
        #expect(
            VoiceMealNoSpeechRetry
                .shouldRestart(channel: 0, domain: domain, code: code, hasText: false, stopping: false, restarts: cap - 1)
        )
        #expect(
            !VoiceMealNoSpeechRetry
                .shouldRestart(channel: 0, domain: domain, code: code, hasText: false, stopping: false, restarts: cap)
        )
    }

    @Test("Text already heard: the error is not swallowed") func notWithText() {
        #expect(
            !VoiceMealNoSpeechRetry
                .shouldRestart(channel: 0, domain: domain, code: code, hasText: true, stopping: false, restarts: 0)
        )
    }

    @Test("After Stop: no restart") func notWhenStopping() {
        #expect(
            !VoiceMealNoSpeechRetry
                .shouldRestart(channel: 0, domain: domain, code: code, hasText: false, stopping: true, restarts: 0)
        )
    }

    @Test("The second recognizer is never restarted (it is dropped)") func secondaryNotRestarted() {
        #expect(
            !VoiceMealNoSpeechRetry
                .shouldRestart(channel: 1, domain: domain, code: code, hasText: false, stopping: false, restarts: 0)
        )
    }

    @Test("Backoff grows per restart") func backoff() {
        #expect(VoiceMealNoSpeechRetry.backoff(restart: 1) == .milliseconds(300))
        #expect(VoiceMealNoSpeechRetry.backoff(restart: 3) == .milliseconds(900))
    }

    @Test("Other errors still fail") func otherErrors() {
        #expect(
            !VoiceMealNoSpeechRetry
                .shouldRestart(channel: 0, domain: domain, code: 1101, hasText: false, stopping: false, restarts: 0)
        )
        #expect(
            !VoiceMealNoSpeechRetry
                .shouldRestart(channel: 0, domain: "kLSRErrorDomain", code: code, hasText: false, stopping: false, restarts: 0)
        )
    }
}
