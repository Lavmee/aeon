import AeonCore
import SwiftUI
import UIKit

/// A file going with the next message: a photo or a document from the phone.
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
    let preview: UIImage?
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

    /// A photo, from the library or the camera, as Claude reads one best: a JPEG no longer than
    /// 2048 pixels on its long side.
    func addPhoto(_ image: UIImage, name: String = "photo.jpg", host: RemoteHost?) async {
        guard let (jpeg, preview) = await Self.prepare(image) else {
            items.append(ComposerAttachment(name: name, preview: nil, state: .failed(String(localized: "Couldn't read the photo"))))
            return
        }
        add(name: name, data: jpeg, preview: preview, host: host)
    }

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
        if isImage, !["png", "jpg", "jpeg", "gif", "webp"].contains(ext), let image = UIImage(data: data) {
            await addPhoto(image, name: url.deletingPathExtension().lastPathComponent + ".jpg", host: host)
            return
        }
        // Decoding a picture for its thumbnail is work for another thread.
        let preview: UIImage? = isImage
            ? await Task.detached { UIImage(data: data)?.preparingThumbnail(of: CGSize(width: 160, height: 160)) }.value
            : nil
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

    private func add(name: String, data: Data, preview: UIImage?, host: RemoteHost?) {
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
    private static func prepare(_ image: UIImage) async -> (Data, UIImage)? {
        await Task.detached {
            let scaled = image.scaled(toLongSide: 2048)
            guard let jpeg = scaled.jpegData(compressionQuality: 0.85) else { return nil }
            return (jpeg, scaled.preparingThumbnail(of: scaled.size.fitting(160)) ?? scaled)
        }.value
    }
}

private extension UIImage {
    /// At most `side` pixels on its long side, drawn upright.
    func scaled(toLongSide side: CGFloat) -> UIImage {
        let pixels = CGSize(width: size.width * scale, height: size.height * scale)
        let factor = min(1, side / max(pixels.width, pixels.height))
        let target = CGSize(width: (pixels.width * factor).rounded(), height: (pixels.height * factor).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            draw(in: CGRect(origin: .zero, size: target))
        }
    }
}

private extension CGSize {
    /// This shape, `side` on its long side.
    func fitting(_ side: CGFloat) -> CGSize {
        let factor = side / max(width, height, 1)
        return CGSize(width: width * factor, height: height * factor)
    }
}
