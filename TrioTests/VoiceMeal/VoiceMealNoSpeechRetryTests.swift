import Testing
@testable import Trio

@Suite("Voice meal: early no-speech restarts the recognizer") struct VoiceMealNoSpeechRetryTests {
    private let domain = VoiceMealNoSpeechRetry.domain
    private let code = VoiceMealNoSpeechRetry.code

    @Test("1110 before any text and before Stop restarts") func restartsEarlyNoSpeech() {
        #expect(VoiceMealNoSpeechRetry.shouldRestart(domain: domain, code: code, hasText: false, stopping: false, restarts: 0))
    }

    @Test("Restarts stop after the cap") func capped() {
        let cap = VoiceMealNoSpeechRetry.maxRestartsPerChannel
        #expect(
            VoiceMealNoSpeechRetry
                .shouldRestart(domain: domain, code: code, hasText: false, stopping: false, restarts: cap - 1)
        )
        #expect(!VoiceMealNoSpeechRetry.shouldRestart(domain: domain, code: code, hasText: false, stopping: false, restarts: cap))
    }

    @Test("Text already heard: the error is not swallowed") func notWithText() {
        #expect(!VoiceMealNoSpeechRetry.shouldRestart(domain: domain, code: code, hasText: true, stopping: false, restarts: 0))
    }

    @Test("After Stop: no restart") func notWhenStopping() {
        #expect(!VoiceMealNoSpeechRetry.shouldRestart(domain: domain, code: code, hasText: false, stopping: true, restarts: 0))
    }

    @Test("Other errors still fail") func otherErrors() {
        #expect(!VoiceMealNoSpeechRetry.shouldRestart(domain: domain, code: 1101, hasText: false, stopping: false, restarts: 0))
        #expect(
            !VoiceMealNoSpeechRetry
                .shouldRestart(domain: "kLSRErrorDomain", code: code, hasText: false, stopping: false, restarts: 0)
        )
    }
}
