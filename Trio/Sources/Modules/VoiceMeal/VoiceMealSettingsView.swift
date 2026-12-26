import SwiftUI
import Swinject

/// The three disclosure points shown under the toggle, in the opt-in alert and in the "?" hint.
enum VoiceMealDisclosure {
    static var estimates: String {
        String(
            localized: "Values are estimates and can be wrong. Always check them before you confirm — you are responsible for the dose."
        )
    }

    static var privacy: String {
        String(
            localized: "Your voice recording, meal description and meal photos are sent to OpenAI; food names are sent to Open Food Facts. No glucose, insulin or settings data is sent."
        )
    }

    static var scope: String {
        String(localized: "It only fills in the meal fields. It never saves an entry or gives a bolus.")
    }

    static var all: String { [estimates, privacy, scope].joined(separator: "\n\n") }
}

/// Opt-in decision logic. Turning on only becomes effective after `confirm()`; turning off is immediate.
struct VoiceMealOptIn: Equatable {
    private(set) var isEnabled: Bool
    private(set) var isAlertPending = false

    init(isEnabled: Bool) { self.isEnabled = isEnabled }

    mutating func request(_ newValue: Bool) {
        if newValue {
            guard !isEnabled else { return }
            isAlertPending = true
        } else {
            isEnabled = false
            isAlertPending = false
        }
    }

    mutating func confirm() {
        guard isAlertPending else { return }
        isAlertPending = false
        isEnabled = true
    }

    mutating func cancel() { isAlertPending = false }
}

/// One toggle with the disclosure under it and an explicit opt-in alert. No key field: the key is bundled at build time.
/// Same structure as the other Trio toggle screens (e.g. Calendar Events): hint row + "?" help sheet.
struct VoiceMealSettingsView: View {
    let settingsManager: SettingsManager
    @State private var optIn: VoiceMealOptIn
    @State private var shouldDisplayHint: Bool = false
    @State private var hintDetent = PresentationDetent.large
    @State private var selectedVerboseHint: AnyView?
    @State private var hintLabel: String?
    @State private var decimalPlaceholder: Decimal = 0.0

    @Environment(\.colorScheme) var colorScheme
    @Environment(AppState.self) var appState

    init(resolver: Resolver) {
        let manager = resolver.resolve(SettingsManager.self)!
        settingsManager = manager
        _optIn = State(initialValue: VoiceMealOptIn(isEnabled: manager.settings.voiceMealEnabled))
    }

    private var title: String { String(localized: "Meal analysis (AI)") }

    var body: some View {
        List {
            SettingInputSection(
                decimalValue: $decimalPlaceholder,
                booleanValue: Binding(
                    get: { optIn.isEnabled },
                    set: { optIn.request($0) }
                ),
                shouldDisplayHint: $shouldDisplayHint,
                selectedVerboseHint: Binding(
                    get: { selectedVerboseHint },
                    set: {
                        selectedVerboseHint = $0.map { AnyView($0) }
                        hintLabel = title
                    }
                ),
                units: settingsManager.settings.units,
                type: .boolean,
                label: title,
                miniHint: String(localized: "Fill in carbs, fat and protein from a described or photographed meal."),
                verboseHint: VStack(alignment: .leading, spacing: 10) {
                    Text("Default: OFF").bold()
                    Text(
                        "When enabled, the meal screen shows two buttons: describe the meal and photo. You type or dictate the meal, add a photo if you like, and tap Analyse. Trio looks up the nutrition and fills in carbs, fat and protein for you to review."
                    )
                    Text(VoiceMealDisclosure.estimates)
                    Text(VoiceMealDisclosure.privacy)
                    Text(VoiceMealDisclosure.scope)
                },
                headerText: title,
                footerText: VoiceMeal.bundledAPIKey() == nil
                    ? VoiceMealDisclosure
                    .all + "\n\n" + String(localized: "This build has no OpenAI key; the meal buttons stay hidden.")
                    : VoiceMealDisclosure.all
            )
        }
        .alert(title, isPresented: Binding(
            get: { optIn.isAlertPending },
            set: { if !$0 { optIn.cancel() } }
        )) {
            Button("I understand, turn on") { optIn.confirm() }
            Button("Cancel", role: .cancel) { optIn.cancel() }
        } message: {
            Text(VoiceMealDisclosure.all)
        }
        .listSectionSpacing(sectionSpacing)
        .sheet(isPresented: $shouldDisplayHint) {
            SettingInputHintView(
                hintDetent: $hintDetent,
                shouldDisplayHint: $shouldDisplayHint,
                hintLabel: hintLabel ?? "",
                hintText: selectedVerboseHint ?? AnyView(EmptyView()),
                sheetTitle: String(localized: "Help", comment: "Help sheet title")
            )
        }
        .scrollContentBackground(.hidden).background(appState.trioBackgroundColor(for: colorScheme))
        .navigationTitle("Meal analysis (AI)")
        .navigationBarTitleDisplayMode(.automatic)
        .onChange(of: optIn.isEnabled) { _, newValue in
            settingsManager.settings.voiceMealEnabled = newValue
        }
    }
}
