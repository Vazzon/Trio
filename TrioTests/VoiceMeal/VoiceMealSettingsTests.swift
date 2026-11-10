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
