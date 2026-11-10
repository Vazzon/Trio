import SwiftUI
import Swinject

/// One toggle, one privacy sentence. No key field: the key is bundled at build time.
struct VoiceMealSettingsView: View {
    let settingsManager: SettingsManager
    @State private var enabled: Bool

    init(resolver: Resolver) {
        let manager = resolver.resolve(SettingsManager.self)!
        settingsManager = manager
        _enabled = State(initialValue: manager.settings.voiceMealEnabled)
    }

    var body: some View {
        Form {
            Section(
                content: {
                    Toggle("Voice meal entry", isOn: $enabled)
                },
                header: { Text("Voice meal entry") },
                footer: {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(
                            "Only the transcript text is sent to OpenAI and Open Food Facts; no glucose, insulin or settings data."
                        )
                        if VoiceMeal.bundledAPIKey() == nil {
                            Text("This build has no OpenAI key; the mic button stays hidden.")
                        }
                    }
                }
            )
        }
        .navigationTitle("Voice meal entry")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: enabled) { _, newValue in
            settingsManager.settings.voiceMealEnabled = newValue
        }
    }
}
