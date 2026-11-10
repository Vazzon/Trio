# APS: algorithm, pumps, CGM
Hands off on a feature branch. Every edit here asks first (guard), because it changes insulin dosing.

## aps
Lives in: `Trio/Sources/APS/**`. Entry `APSManager.swift` (loop cycle), `DeviceDataManager.swift` (pump), `FetchGlucoseManager.swift` (CGM), `OpenAPS/` + `OpenAPSSwift/` (oref; Swift port is current, `AlgorithmPackage/` holds its tests), `Storage/` (carbs, glucose, pump history, TDD, overrides, temp targets).
Edit together: anything in `Storage/` that changes what is stored → Nightscout upload + Core Data model (architecture.md).
Invariants: the feature reads nothing from here except `CarbsStorage` through the existing save path.
Pitfalls: a change here is a behaviour change of the loop — it shows up in Sebastian's Trio analyses as a changepoint, not as a feature.
