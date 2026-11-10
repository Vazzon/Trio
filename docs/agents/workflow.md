# How we work
- New idea or request → `/capture` (backlog item, no research)
- Item to spec → `/shape <item>` (or `/shape --auto`)
- Ready ticket → `/forge <ticket>`; whole spec → workflow `forge-spec`
- Many new items → workflow `shape-auto`
- Bug or small chore → `/capture` it too; shape gives bugs their own lane and chores the size-S lane

Branch: `feature/voice-carb-entry`, based on the fork's `dev` (what the phone runs). Done = merged into fork `dev`; GitHub builds it with fastlane to TestFlight. Before an upstream PR: drop `.claude/`, `docs/agents/`, `docs/voice-carb-entry/`, rebase onto `nightscout/Trio` `dev`.
