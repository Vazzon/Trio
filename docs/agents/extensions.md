# Extensions: Watch, complication, Live Activity

## extensions
Lives in: `Trio Watch App/`, `Trio Watch App Extension/`, `Trio Watch Complication/`, `LiveActivity/`.
Edit together: data shown on the Watch → `Services/WatchManager` (phone side) + the Watch state model.
Pitfalls: separate targets — a shared type must be in both targets' membership in `project.pbxproj`. Voice meal entry does not touch these in v1.
