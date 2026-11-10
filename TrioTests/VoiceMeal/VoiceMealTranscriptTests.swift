import Testing

@testable import Trio

@Suite("Voice meal transcript segments") struct VoiceMealTranscriptTests {
    @Test("Partials of one segment replace each other") func partials() {
        var t = VoiceMealTranscript()
        _ = t.update("dwa", utteranceEnded: false)
        _ = t.update("dwa jajka", utteranceEnded: false)
        #expect(t.update("dwa jajka i chleb", utteranceEnded: false) == "dwa jajka i chleb")
    }

    @Test("A marked segment end keeps the first sentence after a pause") func markedSegment() {
        var t = VoiceMealTranscript()
        _ = t.update("dwa jajka", utteranceEnded: true)
        _ = t.update("i", utteranceEnded: false)
        #expect(t.update("i łyżka majonezu", utteranceEnded: false) == "dwa jajka i łyżka majonezu")
    }

    @Test("Unmarked restart (shorter, different first word) is a new segment") func unmarkedRestart() {
        var t = VoiceMealTranscript()
        _ = t.update("dwa jajka", utteranceEnded: false)
        #expect(t.update("chleb", utteranceEnded: false) == "dwa jajka chleb")
        #expect(t.update("chleb z masłem", utteranceEnded: false) == "dwa jajka chleb z masłem")
    }

    @Test("A revision of the same segment is not a new segment") func revision() {
        var t = VoiceMealTranscript()
        _ = t.update("Zjadłem dwa jajka", utteranceEnded: false)
        #expect(t.update("zjadłem 2 jajka", utteranceEnded: false) == "zjadłem 2 jajka")
    }

    @Test("A final result repeating the committed segment is not duplicated") func repeatedFinal() {
        var t = VoiceMealTranscript()
        _ = t.update("dwa jajka", utteranceEnded: true)
        #expect(t.update("dwa jajka", utteranceEnded: false) == "dwa jajka")
    }
}
