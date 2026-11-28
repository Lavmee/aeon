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
                    if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                        await attachments.addPhoto(image, host: host)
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

/// The files of the next message, over the field: photos as themselves, documents by name; each
/// with a cross, and a ring while it goes to the Mac.
struct AttachmentStrip: View {
    let attachments: ComposerAttachments

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(attachments.items) { item in
                    tile(item)
                }
            }
            .padding(.horizontal, 2)
            .padding(.top, 8)
        }
        .scrollIndicators(.hidden)
    }

    private func tile(_ item: ComposerAttachment) -> some View {
        ZStack {
            if let preview = item.preview {
                Image(uiImage: preview)
                    .resizable()
                    .scaledToFill()
            } else {
                VStack(spacing: 4) {
                    Image(systemName: "doc")
                        .font(.system(size: 20))
                    Text(item.name)
                        .textStyle(.caption)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 4)
                }
                .foregroundStyle(.inkSecondary)
            }
            switch item.state {
            case .uploading:
                Color.black.opacity(0.35)
                ProgressView()
                    .tint(.white)
            case .failed:
                Color.black.opacity(0.45)
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.white)
            case .uploaded:
                EmptyView()
            }
        }
        .frame(width: 64, height: 64)
        .background(.fillMuted)
        .clipShape(.rect(cornerRadius: 14, style: .continuous))
        .overlay(alignment: .topTrailing) {
            Button("Remove \(item.name)", systemImage: "xmark.circle.fill") {
                attachments.remove(item.id)
            }
            .labelStyle(.iconOnly)
            .font(.system(size: 18))
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, .black.opacity(0.6))
            .buttonStyle(.plain)
            .padding(3)
            .contentShape(.rect.inset(by: -8))
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibility(item))
    }

    private func accessibility(_ item: ComposerAttachment) -> String {
        switch item.state {
        case .uploading: String(localized: "\(item.name), uploading")
        case .uploaded: item.name
        case .failed(let reason): String(localized: "\(item.name), not sent: \(reason)")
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
