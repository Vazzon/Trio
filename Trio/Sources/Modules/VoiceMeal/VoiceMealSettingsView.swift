import SwiftUI
import Swinject

/// One toggle, one privacy sentence. No key field: the key is bundled at build time.
/// Same structure as the other Trio toggle screens (e.g. Calendar Events): hint row + "?" help sheet.
struct VoiceMealSettingsView: View {
    let settingsManager: SettingsManager
    @State private var enabled: Bool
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
        _enabled = State(initialValue: manager.settings.voiceMealEnabled)
    }

    var body: some View {
        List {
            SettingInputSection(
                decimalValue: $decimalPlaceholder,
                booleanValue: $enabled,
                shouldDisplayHint: $shouldDisplayHint,
                selectedVerboseHint: Binding(
                    get: { selectedVerboseHint },
                    set: {
                        selectedVerboseHint = $0.map { AnyView($0) }
                        hintLabel = String(localized: "Voice meal entry")
                    }
                ),
                units: settingsManager.settings.units,
                type: .boolean,
                label: String(localized: "Voice meal entry"),
                miniHint: String(localized: "Fill in carbs, fat and protein from a spoken or photographed meal."),
                verboseHint: VStack(alignment: .leading, spacing: 10) {
                    Text("Default: OFF").bold()
                    Text(
                        "When enabled, the meal screen shows a mic and a photo button. You describe the meal or take a photo, Trio looks up the nutrition and fills in carbs, fat and protein for you to review."
                    )
                    Text("Nothing is saved or dosed on its own. You check the values and confirm the meal yourself.")
                    Text(
                        "Only the transcript text is sent to OpenAI and Open Food Facts; no glucose, insulin or settings data."
                    )
                },
                headerText: String(localized: "Voice meal entry"),
                footerText: VoiceMeal.bundledAPIKey() == nil
                    ? String(localized: "This build has no OpenAI key; the mic button stays hidden.")
                    : nil
            )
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
        .navigationTitle("Voice meal entry")
        .navigationBarTitleDisplayMode(.automatic)
        .onChange(of: enabled) { _, newValue in
            settingsManager.settings.voiceMealEnabled = newValue
        }
    }
}
