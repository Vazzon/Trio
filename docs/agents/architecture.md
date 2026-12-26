# Architecture
Trio is a SwiftUI iOS app on top of LoopKit pump/CGM drivers (git submodules) and the oref algorithm. Read this before a change that spans areas.

## Cross-cutting rules
- **New Swift file → just create it.** `Trio/`, `TrioTests/`, `Model/`, `LiveActivity/` and the Watch folders are synchronized: Xcode compiles every file in them. `project.pbxproj` matches upstream exactly; keep it that way. It is guarded: edits ask first.
- **A file shared with another target** (Watch app, complication, Live Activity) → add it to that target's `membershipExceptions` list in `project.pbxproj`.
- **New service or storage → register it in `Trio/Sources/Assemblies/*Assembly.swift`** (Swinject) and inject with `@Injected()`. Unregistered → crash at first resolve, not at build.
- **New screen → `Trio/Sources/Router/Screen.swift`** case + its `view(resolver:)` branch.
- **New user-facing string → `Trio/Sources/Localizations/Main/Localizable.xcstrings`** (Crowdin syncs it). Permission prompts → `Trio/Resources/Info.plist` + `InfoPlist.xcstrings`. Each key appears once: the camera text covers both Dexcom code scanning and meal photos. On an upstream merge this catalog is the usual conflict; take upstream's side of the hunk and check that our own strings survived.
- **Submodules are upstream code** (`LoopKit/`, `*Kit/`, `trio-oref/`, …). Do not edit them on a feature branch.

## app-core
Lives in: `Trio/Sources/**` outside Modules/Services/Shortcuts/APS, entry `Application/TrioApp.swift`. `Logger/` = structured log (`Core/TrioLogger.swift`), its own Core Data store (`Store/AppLogStore.swift`), pump/CGM log (`DeviceLog/`), Watch log intake (`Watch/`), redacted export (`Export/`).
Edit together: a new model type in `Models/` that is stored → its Core Data entity (see model) and the storage in `APS/Storage/`.
Pitfalls: `Models/` holds plain value types (JSON/Nightscout shapes); Core Data entities live in `Model/` — two places, one concept.

## model
Lives in: `Model/` (Core Data stack, `TrioCoreDataPersistentContainer.xcdatamodeld`, 23 entities, including pump status, TDD, therapy profiles and their switches).
Meal path: `CarbEntryStored` (carbs, fat, protein, `isFPU`, `fpuID`), `MealPresetStored`.
Edit together: an entity attribute → a new model version (lightweight migration) + `Classes+Properties/` + the storage that writes it + Nightscout upload mapping.
Pitfalls: Core Data work runs on background contexts from `CoreDataStack.shared.newTaskContext()` inside `context.perform`; a slow fetch on the main context freezes the UI, and touching a managed object across contexts crashes intermittently.
