# Architecture
Trio is a SwiftUI iOS app on top of LoopKit pump/CGM drivers (git submodules) and the oref algorithm. Read this before a change that spans areas.

## Cross-cutting rules
- **New Swift file → `Trio.xcodeproj/project.pbxproj`.** Upstream sources are registered file by file. A file missing there compiles nowhere. The project file is guarded: edits ask first.
- **Feature code goes into synchronized folders only** (`Trio/Sources/Modules/VoiceMeal/`, `TrioTests/VoiceMeal/`): Xcode picks up every file there, so `project.pbxproj` keeps a 10-line diff against upstream. Same reason the repo does not use XcodeGen: a regenerated project would conflict on every upstream sync.
- **New service or storage → register it in `Trio/Sources/Assemblies/*Assembly.swift`** (Swinject) and inject with `@Injected()`. Unregistered → crash at first resolve, not at build.
- **New screen → `Trio/Sources/Router/Screen.swift`** case + its `view(resolver:)` branch.
- **New user-facing string → `Trio/Sources/Localizations/Main/Localizable.xcstrings`** (Crowdin syncs it). Permission prompts → `Trio/Resources/Info.plist` + `InfoPlist.xcstrings`; no `NSMicrophoneUsageDescription`, `NSSpeechRecognitionUsageDescription` or `NSCameraUsageDescription` today → add before using the mic or camera, or the app crashes.
- **Submodules are upstream code** (`LoopKit/`, `*Kit/`, `trio-oref/`, …). Do not edit them on a feature branch.

## app-core
Lives in: `Trio/Sources/**` outside Modules/Services/Shortcuts/APS, entry `Application/TrioApp.swift`.
Edit together: a new model type in `Models/` that is stored → its Core Data entity (see model) and the storage in `APS/Storage/`.
Pitfalls: `Models/` holds plain value types (JSON/Nightscout shapes); Core Data entities live in `Model/` — two places, one concept.

## model
Lives in: `Model/` (Core Data stack, `TrioCoreDataPersistentContainer.xcdatamodeld`, 18 entities).
Meal path: `CarbEntryStored` (carbs, fat, protein, `isFPU`, `fpuID`), `MealPresetStored`.
Edit together: an entity attribute → a new model version (lightweight migration) + `Classes+Properties/` + the storage that writes it + Nightscout upload mapping.
Pitfalls: Core Data work runs on background contexts via `CoreDataActor` / `NSModelObjectContextExecutor`; touching a managed object across contexts crashes intermittently.
