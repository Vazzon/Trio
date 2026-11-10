import SwiftUI

/// Review screen for a parsed meal. Hands control back through closures; it never saves or doses.
struct VoiceMealReviewView: View {
    @Bindable var model: VoiceMealReviewModel
    let onCancel: () -> Void
    let onUse: () -> Void
    /// Raises the photo request; the pickers live on the sheet root, not here (this view swaps its content while
    /// analysing). nil hides the photo button.
    var onAddPhoto: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(AppState.self) private var appState

    var body: some View {
        NavigationStack {
            content
                .background(appState.trioBackgroundColor(for: colorScheme))
                .navigationTitle(model.isPhotoOnly ? Text("Meal from photo") : Text("Voice meal"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar }
        }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .analysing,
             .idle:
            VStack(spacing: 12) {
                ProgressView()
                Text("Analysing meal…").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case let .failed(message):
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.orange)
                Text(message).multilineTextAlignment(.center)
                photoButton
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready:
            List {
                if !model.skippedFromPhoto.isEmpty {
                    let skipped = model.skippedFromPhoto.joined(separator: ", ")
                    Section {
                        Label("Skipped from the photo (same as rows you changed): \(skipped)", systemImage: "info.circle")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                    .listRowBackground(Color.chart)
                }
                ForEach(model.rows) { row in
                    VoiceMealReviewRowView(model: model, row: row)
                        .swipeActions {
                            Button(role: .destructive) {
                                model.remove(row.id)
                            } label: {
                                Label("Remove", systemImage: "trash")
                            }
                        }
                }
                .listRowBackground(Color.chart)
                Section { footer }.listRowBackground(Color.chart)
                Section { photoButton }.listRowBackground(Color.chart)
            }
            .scrollContentBackground(.hidden)
        }
    }

    @ViewBuilder private var photoButton: some View {
        if let onAddPhoto, model.canAddPhoto {
            Button(action: onAddPhoto) {
                Label(model.usesPhoto ? "Replace photo" : "Add photo", systemImage: "camera")
            }
        }
    }

    private var footer: some View {
        let totals = model.totals
        let whole = VoiceMealReviewRow.wholeString
        return VStack(alignment: .leading, spacing: 4) {
            Text(
                "Total: carbs \(whole(totals.carbs)) g · fat \(whole(totals.fat)) g · protein \(whole(totals.protein)) g"
            )
            .font(.subheadline.bold())
            if model.containsEstimates {
                Label("Contains estimates", systemImage: "questionmark.circle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if case .failed = model.phase {
            ToolbarItem(placement: .cancellationAction) { Button("Close", action: onCancel) }
        } else {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onCancel) }
            ToolbarItem(placement: .confirmationAction) {
                Button("Use", action: onUse).disabled(!model.canUse)
            }
        }
    }
}

private struct VoiceMealReviewRowView: View {
    let model: VoiceMealReviewModel
    let row: VoiceMealReviewRow
    @State private var gramsText: String

    init(model: VoiceMealReviewModel, row: VoiceMealReviewRow) {
        self.model = model
        self.row = row
        _gramsText = State(initialValue: VoiceMealReviewRow.format(row.grams))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(row.name).font(.headline)
                Spacer()
                TextField("0", text: $gramsText)
                    .keyboardType(.decimalPad)
                    .onChange(of: gramsText) {
                        // Every edit goes through the model; a rejected value snaps back to what the totals use.
                        if !model.setGrams(text: gramsText, for: row.id) {
                            gramsText = VoiceMealReviewRow.format(row.grams)
                        }
                    }
                    .multilineTextAlignment(.trailing)
                    .frame(width: 70)
                    .textFieldStyle(.roundedBorder)
                Text("g").foregroundStyle(.secondary)
            }
            let confidence = VoiceMealReviewRow.wholeString(row.confidence * 100)
            Text(
                model.isPhotoOnly
                    ? LocalizedStringKey("Estimated from photo · confidence \(confidence) %")
                    : LocalizedStringKey("You said: \(row.spokenEcho) · confidence \(confidence) %")
            )
            .font(.footnote).foregroundStyle(.secondary)
            let macros = row.macros
            Text(
                "Carbs \(VoiceMealReviewRow.wholeString(macros.carbs)) g · Fat \(VoiceMealReviewRow.wholeString(macros.fat)) g · Protein \(VoiceMealReviewRow.wholeString(macros.protein)) g"
            )
            .font(.subheadline)
            HStack(spacing: 8) {
                Text(row.nutrition.source.badge)
                    .font(.caption2.bold())
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
                if row.isEstimate {
                    Label("estimate", systemImage: "exclamationmark.circle.fill")
                        .font(.caption.bold())
                        .foregroundStyle(.orange)
                }
            }
            if let assumption = row.assumption {
                Text(assumption).font(.caption).foregroundStyle(.secondary)
            }
            if let source = row.macrosSourceName {
                Text("macros from: \(source)").font(.caption).foregroundStyle(.orange)
            }
            if row.isLocked {
                Label("edited by you", systemImage: "pencil").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

#if DEBUG
    private struct PreviewParser: MealParser {
        func parse(_: VoiceMealInput) async throws -> [ParsedFoodItem] {
            [
                ParsedFoodItem(
                    name: "Jajka",
                    brand: nil,
                    quantity: 2,
                    unit: "sztuki",
                    gramsEstimate: 100,
                    confidence: 0.95,
                    assumption: "Około 50 g na jajko."
                ),
                ParsedFoodItem(
                    name: "Majonez",
                    brand: "Winiary",
                    quantity: 1,
                    unit: "łyżka",
                    gramsEstimate: 15,
                    confidence: 0.98,
                    assumption: nil
                )
            ]
        }
    }

    private struct PreviewLookup: NutritionLookup {
        func nutrition(for item: ParsedFoodItem) async throws -> VoiceMealNutrition {
            item.brand == nil
                ? VoiceMealNutrition(per100g: .init(carbs: 1, fat: 10, protein: 13), source: .llmEstimate)
                : VoiceMealNutrition(per100g: .init(carbs: 3, fat: 70, protein: 1), source: .off)
        }
    }

    #Preview("Ready") {
        let model = VoiceMealReviewModel(parser: PreviewParser(), lookup: PreviewLookup())
        return VoiceMealReviewView(model: model, onCancel: {}, onUse: {})
            .environment(AppState())
            .task { await model.analyse(VoiceMealInput(transcript: "2 jajka i łyżka majonezu")) }
    }
#endif
