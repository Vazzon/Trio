import SwiftUI
import Swinject
import UIKit

/// The mic row in the meal section. Renders nothing unless the feature is enabled and a key is bundled.
/// One sheet presentation with its own flow, so a late dismiss of an old sheet cannot cancel a new one.
private struct VoiceMealPresentation: Identifiable {
    let id = UUID()
    let flow: VoiceMealFlow
    /// Started by the sheet when it appears, not by the button.
    let start: VoiceMealFlow.Start
}

struct VoiceMealEntryRow: View {
    let state: Treatments.StateModel
    /// Resolved here, not via `state.settings`: that `@Injected` property is still nil on the first render
    /// of the meal section (crash 2026-11-10). No force unwrap on the dosing screen — no manager, no row.
    let resolver: Resolver
    /// Built on the tap, so a hidden or unused row never allocates a flow.
    @State private var presentation: VoiceMealPresentation?
    /// The last presentation shown, so `onDismiss` (which carries no item) knows which flow to cancel.
    @State private var shown: VoiceMealPresentation?

    /// One presentation at a time: the old flow is torn down before a new one opens.
    private func present(_ start: VoiceMealFlow.Start) {
        // `shown`, not `presentation`: right after Close `presentation` is nil while the old sheet still animates
        // out, and its flow (maybe still listening) must be stopped too. Cancel is idempotent.
        shown?.flow.cancel()
        let next = VoiceMealPresentation(flow: VoiceMealFlow.live(), start: start)
        shown = next
        presentation = next
    }

    var body: some View {
        if let settings = resolver.resolve(SettingsManager.self)?.settings,
           VoiceMeal.isAvailable(settings: settings)
        {
            HStack {
                Button {
                    present(.voice)
                } label: {
                    Label("Describe meal", systemImage: "mic")
                }
                Spacer()
                // Picker cancel never reaches `onPhoto`, so no sheet opens.
                VoiceMealPhotoButton(hasPhoto: false, title: "Photo") { jpeg in
                    present(.photo(jpeg))
                }
            }
            .buttonStyle(.borderless)
            .sheet(item: $presentation, onDismiss: {
                // A replaced presentation was already cancelled in `present`; only a real close cancels here,
                // so a late dismiss of an old sheet never touches a newer one.
                if presentation == nil {
                    shown?.flow.cancel()
                    shown = nil
                }
            }) { current in
                VoiceMealSheet(flow: current.flow, start: current.start) {
                    if current.flow.use(on: state) { presentation = nil }
                } onClose: {
                    presentation = nil
                }
            }
        }
    }
}

private struct VoiceMealSheet: View {
    @Bindable var flow: VoiceMealFlow
    let start: VoiceMealFlow.Start
    let onUse: () -> Void
    let onClose: () -> Void

    @State private var photoRequested = false

    // The sheet inherits both from the meal screen that presents it (Treatments.RootView injects AppState).
    @Environment(\.colorScheme) private var colorScheme
    @Environment(AppState.self) private var appState

    var body: some View {
        Group {
            if flow.phase == .review {
                VoiceMealReviewView(
                    model: flow.review,
                    onCancel: onClose,
                    onUse: onUse,
                    onAddPhoto: { photoRequested = true }
                )
            } else {
                NavigationStack {
                    content
                        .background(appState.trioBackgroundColor(for: colorScheme))
                        .navigationTitle(isPhotoStart ? Text("Meal from photo") : Text("Voice meal"))
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button(isMessage ? "Close" : "Cancel", action: onClose)
                            }
                        }
                }
            }
        }
        // Photo pickers live here, on a view that stays while the review swaps to "analysing" under a presented cover.
        .voiceMealPhotoPicker(isRequested: $photoRequested) { flow.addPhoto($0) }
        // On appear, so the flow starts only once the sheet is really on screen (idle guard: once per appearance).
        .task { await flow.start(start) }
        .onChange(of: flow.phase) {
            if flow.phase == .closed { onClose() }
        }
        .alert("Use Apple's servers?", isPresented: consentBinding) {
            Button("Allow") { flow.answerConsent(allow: true) }
            Button("Cancel", role: .cancel) { flow.answerConsent(allow: false) }
        } message: {
            Text("Speech recognition for this language is not available on your phone. Apple's servers will process the audio.")
        }
    }

    private var isPhotoStart: Bool {
        if case .photo = start { return true }
        return false
    }

    private var isMessage: Bool {
        if case .message = flow.phase { return true }
        return false
    }

    private var consentBinding: Binding<Bool> {
        Binding(get: { flow.phase == .needsConsent }, set: { _ in })
    }

    @ViewBuilder private var content: some View {
        switch flow.phase {
        case .listening:
            VStack(spacing: 20) {
                Image(systemName: "mic.fill").font(.system(size: 48)).foregroundStyle(.red)
                Text(flow.partialTranscript.isEmpty ? "Listening…" : flow.partialTranscript)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(flow.partialTranscript.isEmpty ? .secondary : .primary)
                Button {
                    Task { await flow.stop() }
                } label: {
                    Label("Stop", systemImage: "stop.circle.fill").font(.title2)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case let .message(text, offersSettings):
            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.orange)
                Text(text).multilineTextAlignment(.center)
                if offersSettings {
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .idle:
            Text("Starting…").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        default:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
