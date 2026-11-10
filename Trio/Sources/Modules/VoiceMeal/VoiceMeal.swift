import Foundation

/// Voice meal entry: speech or photo → parsed food items → pre-filled meal entry the user confirms.
/// Spec: docs/voice-carb-entry/spec.md
enum VoiceMeal {
    /// Off until the user enables it and stores an API key.
    static let isEnabledByDefault = false
}
