# Extensions: Watch, complication, Live Activity

## extensions
Lives in: `Trio Watch App/`, `Trio Watch App Extension/`, `Trio Watch Complication/`, `LiveActivity/`.
Watch app: `App/` (entry), `State/` (`WatchState`, requests to the phone), `Views/{Main,Glucose,Treatments,Alarms}/`, `Devices/` (CGM read directly by the Watch, Nightscout upload), `Alarms/`. Complication content: `ComplicationState.swift` + `ComplicationViews.swift`. `LiveActivity/Views/MealTimeReminderWidget.swift` = meal timer.
Edit together: data shown on the Watch → `Services/WatchManager` (phone side) + `State/WatchState.swift`; message keys live in `Trio/Sources/Models/WatchMessageKeys.swift`.
Pitfalls: separate targets — a shared type must be in the other target's `membershipExceptions` in `project.pbxproj`. Voice meal entry does not touch these in v1.
