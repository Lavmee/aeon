import AeonCore
import SwiftUI
import UIKit

/// A picture over the whole screen, to look at closely: pinched or tapped twice to zoom, and
/// shared or saved from the corner. One that came with others pages to them on a swipe, and the
/// top says which it is.
struct PictureViewer: View {
    /// The picture opened.
    let key: PictureKey
    let host: RemoteHost
    /// The pictures it came with, itself among them; none for a picture alone.
    var among: [PictureItem] = []
    @Environment(\.dismiss) private var dismiss
    /// The picture paged to, once one was.
    @State private var paged: PictureKey?
    /// The pictures loaded so far: the one on screen is shared from here.
    @State private var images: [PictureKey: UIImage] = [:]

    /// The picture on screen.
    private var current: PictureKey { paged ?? key }

    /// The pictures to page through: those it came with, or itself alone.
    private var pages: [PictureKey] {
        let keys = among.map(\.key)
        return keys.count > 1 && keys.contains(key) ? keys : [key]
    }

    var body: some View {
        let pages = self.pages
        ZStack {
            Color.black.ignoresSafeArea()
            if pages.count > 1 {
                TabView(selection: Binding(get: { current }, set: { paged = $0 })) {
                    ForEach(pages) { page in
                        PicturePage(key: page, host: host) { images[page] = $0 }
                            .tag(page)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .ignoresSafeArea()
            } else {
                PicturePage(key: key, host: host) { images[key] = $0 }
            }
        }
        .overlay(alignment: .top) {
            HStack {
                if let image = images[current] {
                    let picture = Image(uiImage: image)
                    ShareLink(item: picture, preview: SharePreview(name ?? String(localized: "Image"), image: picture)) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 17, weight: .semibold))
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("Share")
                }
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel("Close")
            }
            .tint(.white)
            .overlay { title(pages) }
            .padding(.horizontal, 16)
        }
        .preferredColorScheme(.dark)
    }

    /// The file's name, for a picture the agent gave you.
    private var name: String? {
        among.first { $0.key == current }?.name
    }

    /// Which picture this is, between the buttons: its file's name, and its number among those it
    /// came with. On dark glass, as the picture under it may be white.
    @ViewBuilder
    private func title(_ pages: [PictureKey]) -> some View {
        let number = pages.count > 1 ? pages.firstIndex(of: current).map { $0 + 1 } : nil
        if name != nil || number != nil {
            VStack(spacing: 1) {
                if let name {
                    Text(verbatim: name)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let number {
                    Text("\(number) of \(pages.count)")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: .capsule)
            // Room for the round buttons at both ends.
            .padding(.horizontal, 56)
            .accessibilityElement(children: .combine)
        }
    }
}

/// One picture of the viewer, loaded as its page comes up.
private struct PicturePage: View {
    let key: PictureKey
    let host: RemoteHost
    let onLoad: (UIImage) -> Void
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image {
                ZoomableImage(image: image)
                    .ignoresSafeArea()
                    .accessibilityLabel("Image")
            } else if failed {
                Text("Couldn't load the image")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.7))
            } else {
                ProgressView()
                    .tint(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: key) {
            do {
                let loaded = UIImage(cgImage: try await PictureStore.shared.image(key, from: host))
                image = loaded
                onLoad(loaded)
            } catch {
                failed = true
            }
        }
    }
}

/// The picture in a scroll view, which zooms it as Photos does.
private struct ZoomableImage: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.delegate = context.coordinator
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 6
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.frame = scroll.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.addSubview(imageView)
        context.coordinator.imageView = imageView
        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.zoom(_:)))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)
        return scroll
    }

    func updateUIView(_ scroll: UIScrollView, context: Context) {
        context.coordinator.imageView?.image = image
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    @MainActor
    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        /// In to where it was tapped, or back out.
        @objc func zoom(_ tap: UITapGestureRecognizer) {
            guard let scroll = tap.view as? UIScrollView else { return }
            if scroll.zoomScale > scroll.minimumZoomScale {
                scroll.setZoomScale(scroll.minimumZoomScale, animated: true)
                return
            }
            let point = tap.location(in: imageView)
            let size = CGSize(width: scroll.bounds.width / 3, height: scroll.bounds.height / 3)
            scroll.zoom(to: CGRect(origin: CGPoint(x: point.x - size.width / 2, y: point.y - size.height / 2), size: size), animated: true)
        }
    }
}
