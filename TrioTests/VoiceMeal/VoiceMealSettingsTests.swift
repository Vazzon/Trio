import Foundation
import Testing

@testable import Trio

@Suite("Voice meal settings") struct VoiceMealSettingsTests {
    private func decode(_ json: String) throws -> TrioSettings {
        try JSONDecoder().decode(TrioSettings.self, from: Data(json.utf8))
    }

    @Test("Setting is off by default") func offByDefault() {
        #expect(TrioSettings().voiceMealEnabled == false)
    }

    @Test("Old stored JSON without the key decodes to off") func oldJSONDecodesOff() throws {
        #expect(try decode(#"{"units": "mg/dL", "useLiveActivity": true}"#).voiceMealEnabled == false)
        #expect(try decode("{}").voiceMealEnabled == false)
    }

    @Test("Stored value round-trips") func roundTrip() throws {
        var settings = TrioSettings()
        settings.voiceMealEnabled = true
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(TrioSettings.self, from: data).voiceMealEnabled)
    }

    @Test("Turning on waits for the alert; confirm enables") func optInConfirm() {
        var gate = VoiceMealOptIn(isEnabled: false)
        gate.request(true)
        #expect(gate.isAlertPending)
        #expect(!gate.isEnabled)
        gate.confirm()
        #expect(gate.isEnabled)
        #expect(!gate.isAlertPending)
    }

    @Test("Cancel keeps it off") func optInCancel() {
        var gate = VoiceMealOptIn(isEnabled: false)
        gate.request(true)
        gate.cancel()
        #expect(!gate.isEnabled)
        #expect(!gate.isAlertPending)
    }

    @Test("Turning off is immediate, no alert") func optInOff() {
        var gate = VoiceMealOptIn(isEnabled: true)
        gate.request(false)
        #expect(!gate.isEnabled)
        #expect(!gate.isAlertPending)
    }

    @Test("Confirm without a pending alert does nothing") func confirmWithoutAlert() {
        var gate = VoiceMealOptIn(isEnabled: false)
        gate.confirm()
        #expect(!gate.isEnabled)
    }

    @Test("Already on stays on without an alert") func alreadyOn() {
        var gate = VoiceMealOptIn(isEnabled: true)
        gate.request(true)
        #expect(gate.isEnabled)
        #expect(!gate.isAlertPending)
    }

    @Test("Available only when enabled and key non-blank", arguments: [
        (true, "sk-test", true),
        (true, nil, false),
        (true, "", false),
        (true, "  \n", false),
        (false, "sk-test", false),
        (false, nil, false),
        (false, "", false)
    ] as [(Bool, String?, Bool)]) func truthTable(enabled: Bool, key: String?, expected: Bool) {
        #expect(VoiceMeal.isAvailable(enabled: enabled, apiKey: key) == expected)
    }
}
