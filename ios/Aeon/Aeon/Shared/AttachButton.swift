import PhotosUI
import SwiftUI
import UIKit

/// The composer's plus, as Codex's: photos from the library or the camera, and files, for the
/// next message. What is picked goes to the Mac at once.
struct AttachButton: View {
    let attachments: ComposerAttachments
    @Environment(AppModel.self) private var app
    @State private var showsPhotos = false
    @State private var showsCamera = false
    @State private var showsFiles = false
    @State private var picked: [PhotosPickerItem] = []

    var body: some View {
        Menu {
            Button("Photos", systemImage: "photo.on.rectangle") { showsPhotos = true }
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button("Camera", systemImage: "camera") { showsCamera = true }
            }
            Button("Files", systemImage: "folder") { showsFiles = true }
        } label: {
            ComposerTool(systemImage: "plus")
        }
        .accessibilityLabel("Attach")
        .photosPicker(isPresented: $showsPhotos, selection: $picked, maxSelectionCount: 6, matching: .images)
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            let host = app.remote
            // One after another, so that they stand in the order picked.
            Task {
                for item in items {
                    if let data = try? await item.loadTransferable(type: Data.self) {
                        await attachments.addPhoto(data: data, host: host)
                    }
                }
            }
        }
        .fileImporter(isPresented: $showsFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            let host = app.remote
            Task {
                for url in urls {
                    await attachments.addFile(url, host: host)
                }
            }
        }
        .fullScreenCover(isPresented: $showsCamera) {
            CameraPicker { image in
                let host = app.remote
                Task { await attachments.addPhoto(image, name: "camera.jpg", host: host) }
            }
            .ignoresSafeArea()
        }
    }
}

/// The camera, for a photo to send.
struct CameraPicker: UIViewControllerRepresentable {
    let onImage: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onImage: onImage, dismiss: { dismiss() })
    }

    @MainActor
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onImage: (UIImage) -> Void
        let dismiss: () -> Void

        init(onImage: @escaping (UIImage) -> Void, dismiss: @escaping () -> Void) {
            self.onImage = onImage
            self.dismiss = dismiss
        }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage {
                onImage(image)
            }
            dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            dismiss()
        }
    }
}
