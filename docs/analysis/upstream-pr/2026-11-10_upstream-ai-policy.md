# Upstream PR fit: voice/photo meal entry vs nightscout/Trio policy (2026-11-10)

Question: would `nightscout/Trio` accept the voice/photo meal entry (cloud LLM + Open Food Facts) as a PR?

## Raw findings (gh, read-only)

- PR #888 "Ai Features Suite" — CLOSED. Maintainer dnzxy, 2025-12-14 (comment 3651397154):
  - "A portion of the features (Photo Carb Estimation, Claude-o-Tune) introduced here either directly influence or would reasonably be expected to influence insulin dosing decisions. That is a line we cannot cross with a generic LLM integration."
  - "We will not accept anything into Trio that requires users to add Claude (or any other LLM) to the app at this point in time."
  - ML work planned only after the oref JS → Swift port, "with heavy safety clamps, extensive research, and well-reasoned, domain-specific models".
- Issue #953 "Ai for meals" — CLOSED in 3 days; maintainer points to the #888 comment.
- Issue #1675 (AI tab) — CLOSED same day. t1dude: Trio "does not support using AI to make suggestions, decisions, or guess carb amounts from images of food. AI (LLM's) have been proven to be unreliable for this purpose." Trio is "pro AI, but as code assistance".
- Issue #1717 "Camera/OCR-assisted macro entry" — OPEN (2026-11-01). On-device OCR of labels, no LLM. dnzxy is sceptical: checking a prefilled value is easier to skim than typing it; per-serving vs per-100 g panels. paulingham: keen to build it, "needs to be a companion app though, rather than in Trio".
- No open PR with voice/speech/photo meal entry found.

## Analysis

- Our feature needs an OpenAI key and LLM-estimated amounts → exactly what #888 rules out. A PR would be closed on policy, not on code quality.
- Parts that do NOT need an LLM and might fit #1717's direction: on-device speech (SFSpeechRecognizer), Open Food Facts lookup, the review sheet with source badges, "fill fields, never save".
- Their main objection (prefilled numbers get skimmed) applies to us too; our echo/estimate marks are the answer, but they are not convinced yet.

## Options
1. Keep it in the fork (personal), run the validation week.
2. Comment on #1717 with validation data (after the week) and offer the LLM-free slice: speech → on-device parse → OFF → review. Needs a non-LLM parser.
3. Companion app (paulingham's suggestion) writing carbs via Shortcuts/Nightscout — outside Trio, no policy conflict.

## Addendum (same day): Discord + wider search
- Discord: not searchable from here (login-gated, no tool). GitHub Discussions are disabled on nightscout/Trio (`has_discussions: false`).
- #268 "Food Manager & Database" — closed; dnzxy: "Feel free to PR something like this as a service integration, e.g. a 'MyFitnessPal' integration. Not on the roadmap to include this." → an Open Food Facts lookup as a *service integration* (no LLM) is the one door explicitly left open.
- #804 "Favorite foods" — closed as stale (not planned). #964 smart scales — not planned.
- No issue about voice/speech meal entry.
