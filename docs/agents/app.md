# App: modules, services, shortcuts

## modules
Lives in: `Trio/Sources/Modules/<Name>/` (44 modules). Each: `<Name>DataFlow.swift` (namespace + Provider protocol), `<Name>Provider.swift`, `<Name>StateModel.swift`, `View/`.
Notable: `TherapyProfiles` (named profiles, scheduled switches), `Settings/ReportProblem` (in-app problem report with logs), `Stat/View/ViewElements/Export` (PDF report).
Edit together: a new module → `Screen.swift` route; no project file entry (see architecture.md). Start by copying an existing module.

## services
Lives in: `Trio/Sources/Services/**`. Notable: `Storage/Keychain` (secrets such as an API key), `SettingsManager` (user settings, `TrioSettings`), `Network`, `HealthKit`, `RemoteControl` (`RemoteTreatmentGuard` refuses remote insulin or carbs when the sender missed newer treatments), `BolusCalculator`, `BolusSafety`, `TherapyProfiles`, `MealTimeReminder`, `AppAttest`.
Edit together: a new setting → `TrioSettings` field + default + the settings screen in `Modules/` + export (Trio CSV export lists settings).
Pitfalls: secrets go to Keychain, never `TrioSettings` (settings are exported and uploaded).

## shortcuts
Lives in: `Trio/Sources/Shortcuts/**` (AppIntents). `Carbs/AddCarbPresetIntent.swift` = Siri "Add carbs" with carbs, fat, protein, date. `Treatments/OpenTreatmentsIntent.swift` opens the meal / bolus screen.
Edit together: an intent's parameters → its localized titles in `Localizable.xcstrings`.
