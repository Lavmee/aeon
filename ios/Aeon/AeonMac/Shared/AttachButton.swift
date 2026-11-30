import PhotosUI
import SwiftUI

/// The composer's plus on the Mac: photos from the library, and files. What is picked goes to
/// the Mac it is for at once.
struct AttachButton: View {
    let attachments: ComposerAttachments
    @Environment(AppModel.self) private var app
    @State private var showsPhotos = false
    @State private var showsFiles = false
    @State private var picked: [PhotosPickerItem] = []

    var body: some View {
        Menu {
            Button("Photos", systemImage: "photo.on.rectangle") { showsPhotos = true }
            Button("Files", systemImage: "folder") { showsFiles = true }
        } label: {
            ComposerTool(systemImage: "plus")
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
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
    }
}
