import ImageIO
import PhotosUI
import SwiftUI
import UIKit

enum VoiceMealPhoto {
    static let maxSide: CGFloat = 1024
    static let jpegQuality: CGFloat = 0.7

    /// Longest side scaled down to `maxSide` (never up), re-drawn from pixels and JPEG-encoded,
    /// so EXIF, GPS and other metadata of the original never leave the phone. nil when the image has no pixels.
    nonisolated static func prepare(_ image: UIImage) -> Data? {
        let source = image.size
        guard source.width > 0, source.height > 0 else { return nil }
        let ratio = min(1, maxSide / max(source.width, source.height))
        let target = CGSize(
            width: max(1, (source.width * ratio).rounded()),
            height: max(1, (source.height * ratio).rounded())
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let drawn = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return drawn.jpegData(compressionQuality: jpegQuality)
    }

    /// Straight from encoded bytes (library path): ImageIO decodes a thumbnail at most `maxSide` px, honouring
    /// the orientation, so the full-resolution image is never decoded. Re-encoded from pixels: metadata dropped.
    nonisolated static func prepare(imageData data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: min(Int(maxSide), max(width, height)),
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceCreateThumbnailFromImageAlways: true
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: thumbnail).jpegData(compressionQuality: jpegQuality)
    }
}

/// The "Photo" button of the meal row: camera (when the device has one) or library. Cancelling changes nothing.
struct VoiceMealPhotoButton: View {
    let onPhoto: (Data) -> Void

    @State private var requested = false

    var body: some View {
        Button {
            requested = true
        } label: {
            Label("Photo", systemImage: "camera")
        }
        .voiceMealPhotoPicker(isRequested: $requested, onPhoto: onPhoto)
    }
}

extension View {
    /// Owns the photo dialog, camera cover and library picker. Attach it to a view that stays in the hierarchy
    /// for as long as the pickers can be up (never to a button whose screen swaps while analysing); the button
    /// only sets `isRequested`. `onPhoto` fires after the camera cover or library picker is fully gone.
    /// `isLoading` is true from the pick until `onPhoto` or a failed load.
    func voiceMealPhotoPicker(
        isRequested: Binding<Bool>,
        isLoading: Binding<Bool> = .constant(false),
        onPhoto: @escaping (Data) -> Void
    ) -> some View {
        modifier(VoiceMealPhotoPickerModifier(isRequested: isRequested, isLoading: isLoading, onPhoto: onPhoto))
    }
}

private struct VoiceMealPhotoPickerModifier: ViewModifier {
    @Binding var isRequested: Bool
    @Binding var isLoading: Bool
    let onPhoto: (Data) -> Void

    @State private var showCamera = false
    /// True from opening the camera until its cover has finished dismissing (`fullScreenCover` onDismiss).
    @State private var coverUp = false
    @State private var showLibrary = false
    @State private var libraryItem: PhotosPickerItem?
    /// A prepared JPEG waiting for the pickers to be gone.
    @State private var pending: Data?
    /// When the library picker last went away. The photos picker finishes dismissing without a callback, so its
    /// photo is held back for `librarySettle` after that.
    @State private var libraryClosedAt: ContinuousClock.Instant?
    static let librarySettle: Duration = .milliseconds(500)

    func body(content: Content) -> some View {
        content
            .confirmationDialog("Photo of the meal", isPresented: $isRequested) {
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button("Take photo") {
                        coverUp = true
                        showCamera = true
                    }
                }
                Button("Choose from library") { showLibrary = true }
                Button("Cancel", role: .cancel) {}
            }
            .photosPicker(isPresented: $showLibrary, selection: $libraryItem, matching: .images)
            .onChange(of: showLibrary) {
                if showLibrary {
                    libraryClosedAt = nil
                } else {
                    libraryClosedAt = ContinuousClock.now
                    deliver()
                    // Re-check once the settle time is over (the load may have finished long before).
                    Task {
                        try? await Task.sleep(for: VoiceMealPhotoPickerModifier.librarySettle)
                        deliver()
                    }
                }
            }
            .onChange(of: libraryItem) {
                guard let item = libraryItem else { return }
                libraryItem = nil
                isLoading = true
                Task {
                    guard let data = try? await item.loadTransferable(type: Data.self) else {
                        isLoading = false
                        return
                    }
                    let jpeg = await Task.detached { VoiceMealPhoto.prepare(imageData: data) }.value
                    receive(jpeg)
                }
            }
            .fullScreenCover(isPresented: $showCamera, onDismiss: {
                coverUp = false
                deliver()
            }) {
                VoiceMealCameraPicker { image in
                    showCamera = false
                    guard let image else { return }
                    isLoading = true
                    Task {
                        let jpeg = await Task.detached { VoiceMealPhoto.prepare(image) }.value
                        receive(jpeg)
                    }
                }
                .ignoresSafeArea()
            }
    }

    private func receive(_ jpeg: Data?) {
        guard let jpeg else {
            isLoading = false
            return
        }
        pending = jpeg
        deliver()
    }

    /// Hands the photo on only once neither picker is presented or dismissing, so the receiver may change the
    /// screen underneath without tearing a presentation down.
    private func deliver() {
        guard let jpeg = pending, !coverUp, !showCamera, !showLibrary else { return }
        // Library: wait at least `librarySettle` after the picker went away, whichever finishes later with the load.
        if let closed = libraryClosedAt, ContinuousClock.now - closed < Self.librarySettle { return }
        pending = nil
        libraryClosedAt = nil
        isLoading = false
        onPhoto(jpeg)
    }
}

/// `UIImagePickerController` in camera mode. Calls back once: the photo, or nil when cancelled.
struct VoiceMealCameraPicker: UIViewControllerRepresentable {
    let onFinish: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_: UIImagePickerController, context _: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onFinish: (UIImage?) -> Void
        init(onFinish: @escaping (UIImage?) -> Void) { self.onFinish = onFinish }

        func imagePickerController(
            _: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            onFinish(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_: UIImagePickerController) { onFinish(nil) }
    }
}
