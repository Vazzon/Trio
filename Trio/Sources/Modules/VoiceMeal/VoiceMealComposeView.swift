import SwiftUI
import UIKit

/// The screen before the analysis: text, dictation and photo. Nothing leaves it for the parser before "Analyse".
struct VoiceMealComposeView: View {
    @Bindable var flow: VoiceMealFlow
    let onCancel: () -> Void
    /// Raises the photo request; the pickers live on the sheet root.
    let onPickPhoto: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(AppState.self) private var appState

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("E.g. 2 eggs and a tablespoon of mayonnaise", text: $flow.text, axis: .vertical)
                        .lineLimit(4 ... 12)
                    dictation
                }
                .listRowBackground(Color.chart)
                if let notice = flow.notice {
                    Section { noticeRow(notice) }.listRowBackground(Color.chart)
                }
                Section { photo }.listRowBackground(Color.chart)
            }
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .background(appState.trioBackgroundColor(for: colorScheme))
            .navigationTitle("Describe meal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onCancel) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Analyse") { flow.analyse() }.disabled(!flow.canAnalyse)
                }
            }
        }
    }

    @ViewBuilder private var dictation: some View {
        switch flow.dictation {
        case .off:
            Button {
                Task { await flow.startDictation() }
            } label: {
                Label("Dictate", systemImage: "mic")
            }
        case .recording:
            Button(role: .destructive) {
                Task { await flow.stopDictation() }
            } label: {
                Label("Stop recording", systemImage: "stop.circle.fill")
            }
        case .starting:
            progress("Starting…")
        case .transcribing:
            progress("Turning speech into text…")
        }
    }

    private func progress(_ title: LocalizedStringKey) -> some View {
        HStack(spacing: 12) {
            ProgressView()
            Text(title).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func noticeRow(_ notice: VoiceMealFlow.Notice) -> some View {
        Label(notice.text, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        if notice.offersSettings {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
        }
    }

    @ViewBuilder private var photo: some View {
        if let jpeg = flow.photo { VoiceMealPhotoThumbnail(jpeg: jpeg) }
        if flow.isLoadingPhoto {
            ProgressView().accessibilityLabel(Text("Photo of the meal"))
        } else {
            Button(action: onPickPhoto) {
                Label(flow.photo == nil ? "Add photo" : "Replace photo", systemImage: "camera")
            }
        }
        if flow.photo != nil {
            Button(role: .destructive) {
                flow.removePhoto()
            } label: {
                Label("Remove photo", systemImage: "trash")
            }
        }
    }
}

/// Its own view, so typing in the text field does not decode the JPEG again.
private struct VoiceMealPhotoThumbnail: View {
    let jpeg: Data

    var body: some View {
        if let image = UIImage(data: jpeg) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: 200)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel(Text("Photo of the meal"))
        }
    }
}
