import Foundation

/// Voice meal entry: text, dictation or photo → parsed food items → pre-filled meal entry the user confirms.
/// Spec: docs/voice-carb-entry/spec.md
enum VoiceMeal {
    /// Off until the user enables it.
    static let isEnabledByDefault = false

    /// Below this the review screen marks the row as an estimate.
    static let lowConfidence = 0.6

    /// Sanity limits on what the parser may return. Above them the answer is rejected, not clamped.
    static let maxItems = 20
    static let maxGramsPerItem = 2000.0

    /// Sanity limits on per-100 g nutrition. The sum tolerates rounding in food databases. Rejected, not clamped.
    static let maxMacroPer100g = 100.0
    static let maxMacroSumPer100g = 102.0

    /// The key comes from `OPENAI_API_KEY` in the gitignored `ConfigOverride.xcconfig`
    /// (GitHub: repo secret), mapped through Info.plist. Empty or unexpanded → no key.
    static func bundledAPIKey(_ bundle: Bundle = .main) -> String? {
        guard let raw = bundle.object(forInfoDictionaryKey: "OpenAIAPIKey") as? String else { return nil }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty || key.hasPrefix("$(") ? nil : key
    }

    /// The meal buttons show only when the user enabled the feature AND a key is bundled.
    static func isAvailable(enabled: Bool, apiKey: String?) -> Bool {
        guard enabled, let key = apiKey else { return false }
        return !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func isAvailable(settings: TrioSettings, bundle: Bundle = .main) -> Bool {
        isAvailable(enabled: settings.voiceMealEnabled, apiKey: bundledAPIKey(bundle))
    }
}
