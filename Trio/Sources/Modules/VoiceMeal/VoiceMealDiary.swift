import Foundation

/// One logged meal, detached from Core Data (the `isFPU == false` row of a `CarbEntryStored`).
struct VoiceMealDiaryEntry: Identifiable, Equatable {
    let id: UUID
    let date: Date
    let carbs: Double
    let fat: Double
    let protein: Double
    let note: String?

    /// Energy estimate from the macros, whole kcal.
    var kcal: Int { VoiceMealDiary.kcal(carbs: carbs, fat: fat, protein: protein) }

    /// No fat and no protein: the kcal figure is probably an underestimate.
    var isCarbsOnly: Bool { fat == 0 && protein == 0 }

    /// The note, or nil when it is nil or blank. Only rows with one are expandable.
    var trimmedNote: String? {
        guard let note = note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty else { return nil }
        return note
    }
}

/// One calendar day of meals, newest first.
struct VoiceMealDiaryDay: Identifiable, Equatable {
    /// Start of the day in the calendar used for grouping.
    let day: Date
    let entries: [VoiceMealDiaryEntry]

    var id: Date { day }
    var totalKcal: Int { entries.reduce(0) { $0 + $1.kcal } }
}

/// Pure grouping and energy maths for the read-only meal diary. No Core Data, no side effects.
enum VoiceMealDiary {
    static let windowDays = 30

    /// 4 kcal/g carbs and protein, 9 kcal/g fat, rounded to whole kcal.
    static func kcal(carbs: Double, fat: Double, protein: Double) -> Int {
        Int((4 * carbs + 4 * protein + 9 * fat).rounded())
    }

    /// Keeps entries dated in `[now - windowDays, now]`, groups them by calendar day, newest day and newest meal first.
    static func sections(from entries: [VoiceMealDiaryEntry], now: Date, calendar: Calendar) -> [VoiceMealDiaryDay] {
        let start = calendar.date(byAdding: .day, value: -windowDays, to: now) ?? .distantPast
        let visible = entries.filter { $0.date <= now && $0.date >= start }
        let grouped = Dictionary(grouping: visible) { calendar.startOfDay(for: $0.date) }
        return grouped
            .map { VoiceMealDiaryDay(day: $0.key, entries: $0.value.sorted { $0.date > $1.date }) }
            .sorted { $0.day > $1.day }
    }
}
