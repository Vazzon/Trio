# Treatments (meal + bolus screen)
Voice meal entry hooks in here. Open `../voice-carb-entry/spec.md` with this.

## treatments
Lives in: `Trio/Sources/Modules/Treatments/**`, entry `View/TreatmentsRootView.swift`, state `TreatmentsStateModel.swift` (`Treatments.StateModel`, @Observable).
Fields the feature fills: `carbs`, `fat`, `protein`, `note` (all `Decimal` / `String` on the state model). Fill them, never call `saveMeal()` from the feature: the user's existing confirm button does.
Save path: `saveMeal()` → clamps to `maxCarbs` / `maxFat` / `maxProtein` → `CarbsStorage.storeCarbs` → fat/protein become delayed carb-equivalents (FPU) when `useFPUconversion` is on (`APS/Storage/CarbsStorage.swift`).
Edit together: a new field on the screen → `TreatmentsStateModel` + the bolus calculation (`calculateInsulin()`), triggered from `onChange(of: state.carbs)` in `TreatmentsRootView`.
Invariants: nothing reaches `CarbsStorage` or the pump without the user's tap. Validation and limits stay in `saveMeal()`.
Voice meal hook: one line, `VoiceMealEntryRow(state: state)`, right after `carbsTextField().id(FocusedField.carbs)` in the meal Section of `TreatmentsRootView`.
Pitfalls: `@Injected` properties on the state model (`state.settings` …) are nil on the first render of the screen — a view reading them crashes; take services from the root view's `resolver` (optional resolve). `TreatmentsStateModel.swift` is 40 KB and upstream edits it often — keep feature code in its own files and touch this one in as few lines as possible (merge conflicts on the weekly upstream sync).
