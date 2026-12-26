# Voice meal entry — spec

Branch: `feature/voice-carb-entry` (from `nightscout/Trio` `dev`). Status: draft, 2026-11-09.

## Goal

Say what you ate. Trio fills carbs, fat and protein on the meal entry screen. You check the numbers and confirm as you do today.

"Zjadłem 2 jajka i łyżkę majonezu Winiary" → carbs 1 g · fat 21 g · protein 13 g, with a per-item breakdown and the source of every number.

## Non-goals

- No automatic submit. The feature only fills fields; nothing reaches the loop until the user taps the existing confirm button.
- No bolus advice beyond what the existing bolus calculator already shows.
- No on-device LLM in v1. The parser sits behind a protocol so one can slot in later.

## Flow

1. "Describe meal" or "Photo" on the meal section of `TreatmentsRootView` opens the compose screen: editable text, Dictate, photo (attach, replace, remove), Analyse. Dictate records up to 60 s, sends the m4a to OpenAI `gpt-transcribe` and appends the words to the text.
2. "Analyse" is the first moment anything goes to the parser. "Back" in the review returns to the compose screen with text and photo kept. Analyse again: same meal → the same review with the edits; same words and a new photo → re-analysis that keeps the edits; new words or a removed photo → a fresh review.
3. Text and/or photo → **MealParser** (cloud LLM) → structured items.
4. Each item → **NutritionLookup** → macros for the parsed amount.
5. Review sheet: one row per item (name, amount in g, carbs/fat/protein, source badge, confidence). Every row editable or removable. Totals at the bottom.
6. "Use" → writes totals into `TreatmentsStateModel` `carbs`, `fat`, `protein`; item list goes into `note`. The normal treatment flow takes over.

## Components

| Component | Responsibility | Notes |
|---|---|---|
| `VoiceMealComposeView` | text, dictation and photo before the analysis | state lives in `VoiceMealFlow` |
| `VoiceMealRecorder` | mic permission, m4a recording | `NSMicrophoneUsageDescription` in Info.plist; the temporary file is deleted when the recording ends |
| `OpenAITranscriber` | m4a → text, one multipart call over `URLSession` | model `gpt-transcribe`; hints: Polish, English, food brands |
| `MealParser` (protocol) | transcript and/or photo → `[ParsedFoodItem]` | v1 impl: `OpenAIMealParser` |
| `OpenAIMealParser` | one OpenAI REST call over `URLSession` (no SDK), JSON-schema structured output, image input for photos | model `gpt-6.1-terra` in one constant |
| `NutritionLookup` | item → macros per 100 g → scaled to amount | Open Food Facts search API first, then LLM estimate |
| `VoiceMealReviewView` | per-item review + totals | the safety surface — see below |
| Settings | toggle (off by default) | no key field: the key is baked in at build time (see Decisions) |

`ParsedFoodItem`: `name`, `brand?`, `quantity`, `unit` (g, ml, piece, tbsp, tsp, slice, plate…), `grams_estimate`, `confidence` (0–1), `assumption?` (e.g. "medium egg ≈ 50 g").

Macro source badge per item: `OFF` (product match), `OFF generic`, `LLM estimate`. An `LLM estimate` row is visually marked.

## Safety

- Fields are pre-filled, never submitted. Existing validation (max carbs, max fat/protein) still applies.
- Any item with `confidence < 0.6` or source `LLM estimate` is highlighted, and totals show "contains estimates".
- Spoken numbers are echoed back in the review ("2 jajka", "1 łyżka") so a misheard "15"/"50" is visible before confirm.
- Network or API failure → clear error, fields untouched. Never a partial silent fill.
- Feature off by default. No key = no buttons.

## Privacy

- The voice recording, the meal text and meal photos go to OpenAI; food names go to Open Food Facts. No glucose, IOB, settings or identifiers are sent. The setting is named "Meal analysis (AI)" and turning it on needs an explicit confirmation alert.
- Settings screen states this in one sentence next to the toggle.

## Upstream reality

A cloud LLM with a user API key is the weakest point for an upstream PR. Mitigations: off by default, provider behind `MealParser`, no data beyond the meal description. Ask in Trio discussions/Discord before opening the PR.

## Acceptance

- [ ] Saying a 2–3 item meal fills carbs/fat/protein and lists every item with a source badge.
- [ ] Nothing is saved or bolused until the existing confirm action.
- [ ] Editing or removing a row updates the totals.
- [ ] No API key → no meal buttons; API/network error → message, fields unchanged.
- [ ] Polish and English input both parse.

## Validation (personal, before any PR)

One week, every voice entry checked against a manual entry (label/weighed). **Kill signal:** more than 1 in 10 entries with carbs off by more than 20 %. Then the parser or lookup is not good enough to sit next to a dosing screen.

## Decisions

- 2026-11-09 — Portions without grams ("talerz makaronu"): the LLM estimates `grams_estimate`, states the assumption in `assumption`, and the row is marked as an estimate (same treatment as `LLM estimate`). No forced size picker.

- 2026-11-10 — LLM provider: **OpenAI**, called directly over `URLSession`. No SDK: OpenAI ships no official Swift SDK, and a community package is code from people we cannot vet in an app that doses insulin. Trio's own network code (`NightscoutAPI`) is plain `URLSession` too; no Alamofire in the project.
- 2026-11-10 — API key: never in git (the fork `Vazzon/Trio` is public). Locally in the gitignored `ConfigOverride.xcconfig` as `OPENAI_API_KEY`; on GitHub as the repo secret `OPENAI_API_KEY`, appended to `ConfigOverride.xcconfig` by `build_trio.yml` (it already writes that file). `Info.plist` maps `$(OPENAI_API_KEY)`, the app reads it from the bundle. Single user for now; a spending limit on the OpenAI project caps the damage if the key is pulled out of the IPA.
- 2026-11-10 — Model: `gpt-6.1-terra` (official pricing $1 / $5 per 1M tokens in/out; tier between `gpt-6.1-sol` and `gpt-6-luna`). Key and model id verified against `/v1/models` (HTTP 200). Image input and JSON-schema output on this model: verify with the first live call.

- 2026-11-10 — Photo (step 6) built now as a **boost to voice**, not after the validation week (user's call: voice with exact grams works on the phone). The review sheet offers "Add photo"; transcript + photo go to the parser in one call. Amounts the user said always win; the photo only identifies foods/brands and estimates amounts that were not said. A note tag marks photo-assisted entries so the validation week compares voice-only vs voice+photo. **Signal it does not work:** voice+photo entries miss the 20 % carb bar more often than voice-only.

- 2026-11-10 — Photo-only entry added next to voice (user's call after testing voice+photo on the phone). The meal row offers "Describe meal" and "Photo"; photo-only sends just the image. Every amount is then a model estimate, so every row is marked as one. Note tags for the validation week: voice+photo `· foto`, photo-only `· tylko foto`. **Signal it does not work:** photo-only entries miss the 20 % carb bar in more than 1 of 10.

- 2026-11-10 — **Fork-only.** Upstream rejects any LLM that guides dosing (#888, #953, #1675; see `docs/analysis/upstream-pr/2026-11-10_upstream-ai-policy.md`). The feature stays on this fork as a personal, own-risk feature. The kill signal of the validation week still applies. Revisit upstream only for an LLM-free slice (Open Food Facts as a service integration, #268).

- 2026-12-26 — **Compose screen before analysis** (user's call: speech recognition works poorly, and nothing can be fixed before the text is sent). One screen for voice, keyboard and photo: an editable text field, "Dictate" (appends to the text), "Photo" (attach, replace, remove), "Analyse". Nothing goes to the parser before "Analyse". From the review the user can go back to this screen with text and photo kept.
- 2026-12-26 — **Speech to text: OpenAI `gpt-transcribe`** replaces `SFSpeechRecognizer`. The user agreed that the voice recording goes to OpenAI. Same key; $0.0045/min; takes keyword and language hints (Polish, English, brand names). Rejected: Apple `SpeechTranscriber` (no Polish, checked on macOS 26.6), Apple `DictationTranscriber` (has pl_PL, not measured), ElevenLabs Scribe (best for Polish in arXiv 2603.02246, but a second provider and key). No published Polish result for `gpt-transcribe` was found; a live probe with synthetic speech (one Polish, one English sentence with amounts and brands) came back exact, and silence came back as empty text. **Signal it does not work:** it gets numbers or foods wrong on the user's own recordings; then try Scribe.

## Meal diary (Dziennik posiłków)

Read-only screen reached from a book icon in the History "Meals" header (`VoiceMealDiaryLink`, one line in `HistoryRootView+Meals.swift`; opens in a sheet with its own `NavigationStack` — a `navigationDestination` inside the History `List` row would sit in a lazy container). Visible regardless of the voice-meal setting. Lists meals (`CarbEntryStored` with `isFPU == false`, date <= now, last 30 days) newest first, sectioned by calendar day; the header shows day, meal count and total kcal. A row shows time, kcal (4·carbs + 4·protein + 9·fat, rounded), compact C/F/P grams, and a subtle "carbs only" mark when fat and protein are both 0 (kcal then likely underestimates). A row with a note expands/collapses it on tap. Footer states the 4/4/9 estimate. Empty state: `ContentUnavailableView`. No editing, deleting, charts or goals; `CarbsStorage` and Treatments are untouched. Logic: `VoiceMealDiary.swift` (pure, tested in `VoiceMealDiaryTests`), view: `VoiceMealDiaryView.swift`.

## Open questions

1. Open Food Facts coverage for Polish products — is search good enough, or do we need the barcode as a fallback? Probe 2026-11-09: 1/5 answered ("chleb żytni razowy" → match), 4/5 HTTP 503 from `cgi/search.pl` on retry. Coverage still unknown; search reliability is itself a risk → cache hits locally and plan a second source. Probe 2026-11-10 (5 queries each): `cgi/search.pl` 3/5 answered (one 503, one timeout), search-a-licious `search.openfoodfacts.org/search` 5/5 in under 0.3 s, so step 5 uses search-a-licious with one retry and an LLM fallback (`.orchestrator/artifacts/STEP-5/off-probe.md`). Fitatu has good Polish data per the user; whether it has a usable API is unverified.

## Resolved

- FPU: filling `TreatmentsStateModel.fat` / `.protein` uses the same save path as manual entry (`TreatmentsStateModel.swift:689–708`: `fpuID` set when fat or protein > 0; `useFPUconversion` from settings). No extra work.
