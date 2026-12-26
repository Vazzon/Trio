import SwiftUI
import Swinject

/// One sheet presentation with its own flow, so a late dismiss of an old sheet cannot cancel a new one.
private struct VoiceMealPresentation: Identifiable {
    let id = UUID()
    let flow: VoiceMealFlow
    /// Attached when the sheet appears, not by the button.
    let photo: Data?
}

/// The row in the meal section. Renders nothing unless the feature is enabled and a key is bundled.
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
    private func present(photo: Data?) {
        // `shown`, not `presentation`: right after Close `presentation` is nil while the old sheet still animates
        // out, and its flow (maybe still recording) must be stopped too. Cancel is idempotent.
        shown?.flow.cancel()
        let next = VoiceMealPresentation(flow: VoiceMealFlow.live(), photo: photo)
        shown = next
        presentation = next
    }

    var body: some View {
        if let settings = resolver.resolve(SettingsManager.self)?.settings,
           VoiceMeal.isAvailable(settings: settings)
        {
            HStack {
                Button {
                    present(photo: nil)
                } label: {
                    Label("Describe meal", systemImage: "square.and.pencil")
                }
                Spacer()
                // Picker cancel never reaches `onPhoto`, so no sheet opens.
                VoiceMealPhotoButton { present(photo: $0) }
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
                VoiceMealSheet(flow: current.flow, photo: current.photo) {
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
    let photo: Data?
    let onUse: () -> Void
    let onClose: () -> Void

    @State private var photoRequested = false

    var body: some View {
        Group {
            // `.closed` too: after Use the review stays on screen while the sheet slides out.
            if flow.phase == .review || flow.phase == .closed {
                VoiceMealReviewView(
                    model: flow.review,
                    onBack: { flow.back() },
                    onUse: onUse,
                    onAddPhoto: { photoRequested = true }
                )
            } else {
                VoiceMealComposeView(flow: flow, onCancel: onClose, onPickPhoto: { photoRequested = true })
            }
        }
        // Photo pickers live here, on a view that stays while the review swaps to "analysing" under a presented cover.
        .voiceMealPhotoPicker(isRequested: $photoRequested, isLoading: $flow.isLoadingPhoto) { flow.addPhoto($0) }
        .onAppear { flow.open(photo: photo) }
        // A swipe down must not lose a typed or recorded meal; Cancel still closes.
        .interactiveDismissDisabled(flow.hasContent)
    }
}
