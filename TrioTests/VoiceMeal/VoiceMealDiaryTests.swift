import Foundation
import Testing

@testable import Trio

@Suite("Voice meal diary") struct VoiceMealDiaryTests {
    private var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/Warsaw")!
        return cal
    }

    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute))!
    }

    private var now: Date { date(19, 12) }

    private func entry(
        _ d: Date,
        carbs: Double = 10,
        fat: Double = 5,
        protein: Double = 5,
        note: String? = nil
    ) -> VoiceMealDiaryEntry {
        VoiceMealDiaryEntry(id: UUID(), date: d, carbs: carbs, fat: fat, protein: protein, note: note)
    }

    @Test("kcal = 4 carbs + 4 protein + 9 fat, rounded") func kcalFormula() {
        #expect(VoiceMealDiary.kcal(carbs: 50, fat: 10, protein: 20) == 370)
        #expect(VoiceMealDiary.kcal(carbs: 0, fat: 0, protein: 0) == 0)
        #expect(VoiceMealDiary.kcal(carbs: 10.2, fat: 0, protein: 0) == 41) // 40.8
        #expect(VoiceMealDiary.kcal(carbs: 10.1, fat: 0, protein: 0) == 40) // 40.4
        #expect(entry(now, carbs: 50, fat: 10, protein: 20).kcal == 370)
    }

    @Test("Empty input gives no sections") func empty() {
        #expect(VoiceMealDiary.sections(from: [], now: now, calendar: calendar).isEmpty)
    }

    @Test("Future rows are excluded") func futureExcluded() {
        let result = VoiceMealDiary.sections(from: [entry(date(19, 13)), entry(date(19, 11))], now: now, calendar: calendar)
        #expect(result.count == 1)
        #expect(result[0].entries.count == 1)
    }

    @Test("Rows older than 30 days are excluded") func windowEnforced() {
        let old = calendar.date(byAdding: .day, value: -31, to: now)!
        let edge = calendar.date(byAdding: .day, value: -29, to: now)!
        let result = VoiceMealDiary.sections(from: [entry(old), entry(edge)], now: now, calendar: calendar)
        #expect(result.count == 1)
        #expect(result[0].entries[0].date == edge)
    }

    @Test("Grouping splits at midnight, newest first") func midnight() {
        let late = entry(date(18, 23, 59))
        let early = entry(date(19, 0, 1))
        let noon = entry(date(19, 9))
        let result = VoiceMealDiary.sections(from: [late, noon, early], now: now, calendar: calendar)
        #expect(result.count == 2)
        #expect(result[0].day == calendar.startOfDay(for: date(19, 9)))
        #expect(result[0].entries.map(\.date) == [date(19, 9), date(19, 0, 1)])
        #expect(result[1].entries.map(\.date) == [date(18, 23, 59)])
    }

    @Test("Day totals sum the rounded kcal of each meal") func totals() {
        let a = entry(date(19, 8), carbs: 50, fat: 10, protein: 20) // 370
        let b = entry(date(19, 10), carbs: 10, fat: 0, protein: 0) // 40
        let c = entry(date(18, 10), carbs: 25, fat: 0, protein: 0) // 100
        let result = VoiceMealDiary.sections(from: [a, b, c], now: now, calendar: calendar)
        #expect(result[0].totalKcal == 410)
        #expect(result[1].totalKcal == 100)
    }

    @Test("Carbs-only flag needs fat and protein both zero") func carbsOnly() {
        #expect(entry(now, carbs: 30, fat: 0, protein: 0).isCarbsOnly)
        #expect(!entry(now, carbs: 30, fat: 1, protein: 0).isCarbsOnly)
        #expect(!entry(now, carbs: 30, fat: 0, protein: 2).isCarbsOnly)
    }

    @Test("Note: nil, empty and blank are not expandable") func noteHandling() {
        #expect(entry(now, note: nil).trimmedNote == nil)
        #expect(entry(now, note: "").trimmedNote == nil)
        #expect(entry(now, note: "  \n ").trimmedNote == nil)
        #expect(entry(now, note: " pizza ").trimmedNote == "pizza")
    }

    @Test("FPU rows never reach the diary: the fetch predicate filters isFPU") func fpuPredicate() {
        let format = VoiceMealDiaryView.predicate(now: now, calendar: calendar).predicateFormat
        #expect(format.contains("isFPU == 0") || format.contains("isFPU == NO"))
        #expect(format.contains("date >="))
        #expect(format.contains("date <="))
    }
}
