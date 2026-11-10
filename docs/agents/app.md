# App: modules, services, shortcuts

## modules
Lives in: `Trio/Sources/Modules/<Name>/` (45 modules). Each: `<Name>DataFlow.swift` (namespace + Provider protocol), `<Name>Provider.swift`, `<Name>StateModel.swift`, `View/`.
Edit together: a new module → `Screen.swift` route + `project.pbxproj` entries (see architecture.md).
Pitfalls: `Rambafile` templates are stale (still `FreeAPS` paths); copy an existing module instead.

## services
Lives in: `Trio/Sources/Services/**`. Notable: `Storage/Keychain` (secrets such as an API key), `SettingsManager` (user settings, `TrioSettings`), `Network`, `HealthKit`, `RemoteControl`, `BolusCalculator`, `BolusSafety`.
Edit together: a new setting → `TrioSettings` field + default + the settings screen in `Modules/` + export (Trio CSV export lists settings).
Pitfalls: secrets go to Keychain, never `TrioSettings` (settings are exported and uploaded).

## shortcuts
Lives in: `Trio/Sources/Shortcuts/**` (AppIntents). `Carbs/AddCarbPresetIntent.swift` = Siri "Add carbs" with carbs, fat, protein, date.
Edit together: an intent's parameters → its localized titles in `Localizable.xcstrings`.
