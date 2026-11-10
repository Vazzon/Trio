# Voice meal entry (this branch's feature)
Spec: `../voice-carb-entry/spec.md`. Tests: `TrioTests/VoiceMeal/` (`-only-testing:TrioTests/VoiceMealTests`).

## voice-meal
Lives in: `Trio/Sources/Modules/VoiceMeal/**`, namespace `VoiceMeal` (`VoiceMeal.swift`: limits, bundled key). `MealParser.swift` holds `VoiceMealInput`, `ParsedFoodItem`, `MealParserError`; `OpenAIMealParser.swift` is the one network call (Chat Completions, `URLSession`, strict JSON schema, model constant). `VoiceMealNutrition.swift`: macros, source badge (`off` / `offGeneric` / `llmEstimate`), `NutritionLookup` protocol. `VoiceMealReviewModel.swift`: rows, totals, `analyse` (parser → lookup, any error = no rows), `use(on:)` and `VoiceMealFillTarget` (the `Treatments.StateModel` conformance lives here, 0 lines in Treatments). `VoiceMealReviewView.swift`: the review sheet.
Folders: app code and tests sit in Xcode synchronized folders — add files there, never register them in `project.pbxproj`.
Edit together: a new permission (mic, speech, camera) → `Trio/Resources/Info.plist` + `InfoPlist.xcstrings`; a new setting → `TrioSettings` (secrets → Keychain); the hook into the meal screen → `treatments.md`.
Key path: `OPENAI_API_KEY` in gitignored `ConfigOverride.xcconfig` (CI: repo secret, step "Configure OpenAI key" in `build_trio.yml`) → `Info.plist` `OpenAIAPIKey` → `VoiceMeal.bundledAPIKey()`. Live test call without printing the key: read it in a subshell, `curl` `https://api.openai.com/v1/models/gpt-6.1-terra`, print only the status.
Invariants: off by default (`VoiceMeal.isEnabledByDefault`); fills `Treatments.StateModel` fields only, never saves or boluses; only the transcript or photo leaves the phone.
Pitfalls: type names clash with the app module — `MealInput` already exists in oref (`APS/OpenAPSSwift/Meal/MealHistory.swift`); prefix new types with `VoiceMeal` or check `grep -rn 'struct <Name>'` first. Parser answers are rejected, never clamped (`OpenAIMealParser.validate`).
