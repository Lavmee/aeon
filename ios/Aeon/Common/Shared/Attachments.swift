import AeonCore
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

/// A file going with the next message: a photo or a document from this device.
struct ComposerAttachment: Identifiable {
    enum State: Equatable {
        case uploading
        /// On the Mac, here.
        case uploaded(path: String)
        case failed(String)
    }

    let id = UUID()
    let name: String
    /// A photo's thumbnail; a document shows its kind instead.
    let preview: CGImage?
    var state: State
}

/// The files picked for the next message. Each goes to the Mac as soon as it is picked, so that
/// sending waits on nothing; the message then names where it is.
@Observable
@MainActor
final class ComposerAttachments {
    private(set) var items: [ComposerAttachment] = []
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]

    /// The largest file the Mac takes (`MAX_UPLOAD_BYTES` in the daemon).
    static let maxBytes = 20 * 1024 * 1024

    var isEmpty: Bool { items.isEmpty }
    var isUploading: Bool { items.contains { $0.state == .uploading } }

    /// Where the files that made it are on the Mac, in the order they were picked.
    var paths: [String] {
        items.compactMap { item in
            if case .uploaded(let path) = item.state { path } else { nil }
        }
    }

    /// A photo, from the library, the camera or a file, as Claude reads one best: a JPEG no longer
    /// than 2048 pixels on its long side, drawn upright.
    func addPhoto(data: Data, name: String = "photo.jpg", host: RemoteHost?) async {
        guard let (jpeg, preview) = await Self.prepare(data) else {
            items.append(ComposerAttachment(name: name, preview: nil, state: .failed(String(localized: "Couldn't read the photo"))))
            return
        }
        add(name: name, data: jpeg, preview: preview, host: host)
    }

    #if os(iOS)
    /// A photo the camera took.
    func addPhoto(_ image: UIImage, name: String = "photo.jpg", host: RemoteHost?) async {
        guard let data = image.jpegData(compressionQuality: 1) else {
            items.append(ComposerAttachment(name: name, preview: nil, state: .failed(String(localized: "Couldn't read the photo"))))
            return
        }
        await addPhoto(data: data, name: name, host: host)
    }
    #endif

    /// A document from Files, as it is; a picture in a kind Claude doesn't read becomes a JPEG.
    func addFile(_ url: URL, host: RemoteHost?) async {
        let name = url.lastPathComponent
        let data: Data? = await Task.detached {
            let isScoped = url.startAccessingSecurityScopedResource()
            defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
            return try? Data(contentsOf: url)
        }.value
        guard let data else {
            items.append(ComposerAttachment(name: name, preview: nil, state: .failed(String(localized: "Couldn't open the file"))))
            return
        }
        let ext = url.pathExtension.lowercased()
        let isImage = AttachedFiles.isImage(name)
        if isImage, !["png", "jpg", "jpeg", "gif", "webp"].contains(ext) {
            await addPhoto(data: data, name: url.deletingPathExtension().lastPathComponent + ".jpg", host: host)
            return
        }
        // Decoding a picture for its thumbnail is work for another thread.
        let preview: CGImage? = isImage ? await Task.detached { Self.image(data, longSide: 160) }.value : nil
        add(name: name, data: data, preview: preview, host: host)
    }

    func remove(_ id: UUID) {
        tasks[id]?.cancel()
        tasks[id] = nil
        items.removeAll { $0.id == id }
    }

    /// After sending: the next message starts with none.
    func clear() {
        tasks.values.forEach { $0.cancel() }
        tasks = [:]
        items = []
    }

    private func add(name: String, data: Data, preview: CGImage?, host: RemoteHost?) {
        guard data.count <= Self.maxBytes else {
            items.append(ComposerAttachment(name: name, preview: preview, state: .failed(String(localized: "Over 20 MB"))))
            return
        }
        guard let host else {
            items.append(ComposerAttachment(name: name, preview: preview, state: .failed(String(localized: "Not connected"))))
            return
        }
        let item = ComposerAttachment(name: name, preview: preview, state: .uploading)
        items.append(item)
        let id = item.id
        tasks[id] = Task {
            let state: ComposerAttachment.State
            do {
                state = .uploaded(path: try await host.upload(name: name, data: data))
            } catch {
                state = .failed(error.localizedDescription)
            }
            guard !Task.isCancelled, let index = items.firstIndex(where: { $0.id == id }) else { return }
            items[index].state = state
            tasks[id] = nil
        }
    }

    /// The JPEG and a thumbnail, made off the main thread: a photo is megabytes.
    private static func prepare(_ data: Data) async -> (Data, CGImage)? {
        await Task.detached {
            guard let scaled = image(data, longSide: 2048), let preview = image(data, longSide: 160) else { return nil }
            let jpeg = NSMutableData()
            guard let out = CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(out, scaled, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
            guard CGImageDestinationFinalize(out) else { return nil }
            return (jpeg as Data, preview)
        }.value
    }

    /// The picture in `data`, upright and at most `longSide` pixels on its long side.
    nonisolated private static func image(_ data: Data, longSide: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: longSide,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
