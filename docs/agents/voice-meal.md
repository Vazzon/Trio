# Voice meal entry (this branch's feature)
Spec: `../voice-carb-entry/spec.md`. Tests: `TrioTests/VoiceMeal/` (`-only-testing:TrioTests/VoiceMealTests`).

## voice-meal
Lives in: `Trio/Sources/Modules/VoiceMeal/**`, namespace `VoiceMeal` (`VoiceMeal.swift`).
Folders: app code and tests sit in Xcode synchronized folders — add files there, never register them in `project.pbxproj`.
Edit together: a new permission (mic, speech, camera) → `Trio/Resources/Info.plist` + `InfoPlist.xcstrings`; a new setting → `TrioSettings` (secrets → Keychain); the hook into the meal screen → `treatments.md`.
Invariants: off by default (`VoiceMeal.isEnabledByDefault`); fills `Treatments.StateModel` fields only, never saves or boluses; only the transcript or photo leaves the phone.
