import CoreData
import SwiftUI

/// Small button for the History meals header: opens the read-only meal diary in a sheet
/// (a `navigationDestination` inside the History `List` row would sit in a lazy container).
struct VoiceMealDiaryLink: View {
    @State private var isShowing = false

    var body: some View {
        Button { isShowing = true } label: {
            Image(systemName: "book.pages").foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text("Meal diary"))
        .sheet(isPresented: $isShowing) {
            NavigationStack {
                VoiceMealDiaryView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { isShowing = false }
                        }
                    }
            }
        }
    }
}

/// Read-only list of the last 30 days of meals, by day, with estimated kcal. Never edits or deletes.
struct VoiceMealDiaryView: View {
    @FetchRequest(
        entity: CarbEntryStored.entity(),
        sortDescriptors: [NSSortDescriptor(keyPath: \CarbEntryStored.date, ascending: false)],
        predicate: VoiceMealDiaryView.predicate(now: Date()),
        animation: .default
    ) private var stored: FetchedResults<CarbEntryStored>

    @State private var expanded: Set<UUID> = []

    @Environment(\.colorScheme) private var colorScheme
    @Environment(AppState.self) private var appState

    /// Meal rows only (`isFPU == NO`); the carb-equivalent rows would double-count.
    static func predicate(now: Date, calendar: Calendar = .current) -> NSPredicate {
        let start = calendar.date(byAdding: .day, value: -VoiceMealDiary.windowDays, to: now) ?? .distantPast
        return NSPredicate(format: "isFPU == NO AND date >= %@ AND date <= %@", start as NSDate, now as NSDate)
    }

    /// Stable id for a row without one, so its expanded state survives re-renders.
    static func fallbackID(_ row: CarbEntryStored) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012lx", abs(row.objectID.hashValue) & 0xFFFF_FFFF_FFFF)) ??
            UUID()
    }

    private var days: [VoiceMealDiaryDay] {
        let entries = stored.compactMap { row -> VoiceMealDiaryEntry? in
            guard !row.isFPU, let date = row.date else { return nil }
            return VoiceMealDiaryEntry(
                id: row.id ?? VoiceMealDiaryView.fallbackID(row),
                date: date,
                carbs: row.carbs,
                fat: row.fat,
                protein: row.protein,
                note: row.note
            )
        }
        return VoiceMealDiary.sections(from: entries, now: Date(), calendar: .current)
    }

    var body: some View {
        let days = days
        Group {
            if days.isEmpty {
                ContentUnavailableView(
                    String(localized: "No meals logged"),
                    systemImage: "fork.knife",
                    description: Text("Meals from the last 30 days show up here.")
                )
            } else {
                List {
                    ForEach(days) { day in
                        Section {
                            ForEach(day.entries) { entry in
                                VoiceMealDiaryRow(entry: entry, isExpanded: expanded.contains(entry.id)) {
                                    toggle(entry)
                                }
                            }
                            .listRowBackground(Color.chart)
                        } header: {
                            VoiceMealDiaryHeader(day: day)
                        }
                    }
                    Section {} footer: {
                        Text("Estimate: 4 kcal per gram of carbs and protein, 9 per gram of fat.")
                    }
                }
                .scrollContentBackground(.hidden)
            }
        }
        .background(appState.trioBackgroundColor(for: colorScheme))
        .navigationTitle(Text("Meal diary"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func toggle(_ entry: VoiceMealDiaryEntry) {
        guard entry.trimmedNote != nil else { return }
        withAnimation {
            if !expanded.insert(entry.id).inserted { expanded.remove(entry.id) }
        }
    }
}

private struct VoiceMealDiaryHeader: View {
    let day: VoiceMealDiaryDay

    private var label: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day.day) { return String(localized: "Today") }
        if calendar.isDateInYesterday(day.day) { return String(localized: "Yesterday") }
        return day.day.formatted(date: .abbreviated, time: .omitted)
    }

    var body: some View {
        HStack {
            Text(label).bold()
            Spacer()
            Text("Meals: \(day.entries.count) · \(day.totalKcal) kcal")
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .textCase(nil)
    }
}

private struct VoiceMealDiaryRow: View {
    let entry: VoiceMealDiaryEntry
    let isExpanded: Bool
    let onTap: () -> Void

    private func grams(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0 ... 1)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(entry.date.formatted(date: .omitted, time: .shortened)).foregroundStyle(.secondary)
                Spacer()
                Text("\(entry.kcal) kcal").bold()
            }
            HStack {
                Text("C \(grams(entry.carbs)) · F \(grams(entry.fat)) · P \(grams(entry.protein)) g")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if entry.isCarbsOnly {
                    Spacer()
                    Text("carbs only").font(.caption2).foregroundStyle(.tertiary)
                }
            }
            if let note = entry.trimmedNote {
                HStack(alignment: .top) {
                    Image(systemName: "square.and.pencil")
                    Text(note)
                        .lineLimit(isExpanded ? nil : 1)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
    }
}
