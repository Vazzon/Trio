import Testing

@testable import Trio

@Suite("Voice meal entry") struct VoiceMealTests {
    @Test("Feature is off by default") func offByDefault() {
        #expect(VoiceMeal.isEnabledByDefault == false)
    }
}
