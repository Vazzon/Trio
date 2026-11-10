# Agent playbook
Start here. One line per doc: open it when the trigger fits.

- `architecture.md`: before touching more than one area, Core Data, DI, routing or the Xcode project
- `voice-meal.md`: before adding feature code (where files go, what to edit together)
- `treatments.md`: before editing the meal / bolus screen (voice meal entry lands here)
- `app.md`: before editing a module, a service or a Shortcut
- `aps.md`: before reading or touching the algorithm, pumps or CGM (edits ask first)
- `extensions.md`: before editing the Watch app or Live Activity
- `workflow.md`: before starting new work
- `graph/graph.md`: generated area graph (never edit by hand)
- `../../GLOSSARY.md`: domain terms
- `../voice-carb-entry/spec.md`: the feature this branch builds

Tests: while working, run only the affected class: `xcodebuild test -workspace Trio.xcworkspace -scheme "Trio Tests" -destination 'platform=iOS Simulator,OS=26.5,name=iPhone 17 Pro' -only-testing:TrioTests/<Class> CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER=` (ad-hoc signing: without it the test host crashes on Keychain; never `CODE_SIGNING_ALLOWED=NO`). Run the full `Trio Tests` scheme before merging into `dev` (that build goes to TestFlight and onto a phone that doses insulin). Algorithm-only: `swift test --package-path AlgorithmPackage`.

Drift hook: changing structure in an area blocks the session end until that area's doc is updated.
