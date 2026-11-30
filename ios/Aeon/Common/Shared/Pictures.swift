import AeonCore
import CryptoKit
import ImageIO
import SwiftUI

/// A picture in a transcript line: its number among the line's pictures, and its size in pixels
/// when the Mac told it with the line.
struct PicturePlace: Hashable, Sendable {
    let index: Int
    var width: Int?
    var height: Int?

    /// Width over height.
    var aspect: CGFloat? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        return CGFloat(width) / CGFloat(height)
    }
}

/// A picture of a transcript line, by its place: the line, and where in it. The Mac sends lines
/// without the pictures' bytes; this is how one is asked for.
struct LinePicture: Hashable, Sendable {
    let line: UInt64
    let place: PicturePlace
}

/// A picture as the app lays it out: where it is, and its proportions when known.
struct PictureItem: Hashable, Sendable, Identifiable {
    let key: PictureKey
    /// Width over height; unknown for a file sent from a phone.
    let aspect: CGFloat?
    var id: String { key.id }
}

/// A picture on one of the Macs.
struct PictureKey: Hashable, Sendable, Identifiable {
    let hostId: String
    let source: ImageSource

    var id: String {
        switch source {
        case .line(let session, let line, let index): "\(hostId)/\(session)/\(line)/\(index)"
        case .upload(let path): "\(hostId)/upload/\(path)"
        }
    }

    /// Its file in the cache: the place hashed, as a path may say anything.
    fileprivate var fileName: String {
        SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Pictures from the Macs, fetched when shown and kept: in memory while the app runs, and their
/// bytes in Caches, which the system may clear (they come from the Mac again). Kept as `CGImage`,
/// which both platforms draw.
@MainActor
final class PictureStore {
    static let shared = PictureStore()

    private let memory = NSCache<NSString, CGImage>()
    private var loading: [String: Task<CGImage, any Error>] = [:]
    private let folder: URL?

    private init() {
        memory.totalCostLimit = 160 * 1024 * 1024
        let caches = try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        folder = caches?.appending(path: "Pictures", directoryHint: .isDirectory)
        if let folder {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    /// The picture, when it is in memory already.
    func cached(_ key: PictureKey) -> CGImage? {
        memory.object(forKey: key.id as NSString)
    }

    /// The picture from memory, the cache, or the Mac; asked of the Mac once however many wait.
    func image(_ key: PictureKey, from host: RemoteHost) async throws -> CGImage {
        if let image = cached(key) { return image }
        let id = key.id
        let task = loading[id] ?? {
            let file = folder?.appending(path: key.fileName)
            let task = Task.detached(priority: .userInitiated) { () throws -> CGImage in
                let data: Data
                if let file, let kept = try? Data(contentsOf: file) {
                    data = kept
                } else {
                    data = try await host.image(key.source)
                    if let file { try? data.write(to: file, options: .atomic) }
                }
                guard let image = Self.decode(data) else { throw RemoteError(String(localized: "Couldn't open the image")) }
                return image
            }
            loading[id] = task
            return task
        }()
        defer { loading[id] = nil }
        let image = try await task.value
        memory.setObject(image, forKey: id as NSString, cost: image.width * image.height * 4)
        return image
    }

    /// At most 2048 px on a side, enough for the whole screen; decoded off the main thread.
    nonisolated static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

/// A picture of the Mac's, loaded as it comes on screen. Filled into the frame it is given (`fill`)
/// or shown whole at its own proportions.
struct PictureView: View {
    let key: PictureKey
    let host: RemoteHost
    var fill = true
    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                if fill {
                    Rectangle()
                        .fill(.fillMuted)
                        .overlay {
                            Image(decorative: image, scale: 1)
                                .resizable()
                                .scaledToFill()
                        }
                        .clipped()
                } else {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFit()
                }
            } else {
                Rectangle()
                    .fill(.fillMuted)
                    .overlay {
                        if failed {
                            Image(systemName: "photo")
                                .font(.system(size: 20))
                                .foregroundStyle(.inkMuted)
                        } else {
                            ProgressView()
                        }
                    }
                    .frame(minHeight: fill ? nil : 180)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Image")
        .accessibilityAddTraits(.isImage)
        .task(id: key) {
            if let kept = PictureStore.shared.cached(key) {
                image = kept
                return
            }
            do {
                image = try await PictureStore.shared.image(key, from: host)
            } catch {
                failed = true
            }
        }
    }
}
