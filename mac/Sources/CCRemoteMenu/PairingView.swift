import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

struct PairingView: View {
    static let windowID = "pairing"

    let controller: DaemonController
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        VStack(spacing: 16) {
            if let pairing = controller.pairing {
                if let device = pairing.pairedDevice {
                    success(device)
                } else {
                    code(pairing)
                }
            } else {
                ProgressView()
                    .frame(width: 260, height: 260)
            }
        }
        .padding(24)
        .frame(width: 340)
    }

    private func code(_ pairing: DaemonController.Pairing) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = pairing.expiresAt.timeIntervalSince(context.date)
            VStack(spacing: 16) {
                Text("Отсканируйте камерой iPhone в приложении CC Remote")
                    .font(.headline)
                    .multilineTextAlignment(.center)

                QRCodeImage(text: pairing.uri)
                    .frame(width: 260, height: 260)
                    .opacity(remaining > 0 ? 1 : 0.15)

                if remaining > 0 {
                    Text("Код одноразовый, действует ещё \(Self.format(remaining))")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                } else {
                    Text("Срок действия кода истёк")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Button("Скопировать ссылку") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(pairing.uri, forType: .string)
                    }
                    Button("Новый код") {
                        Task { await controller.beginPairing() }
                    }
                }
            }
        }
    }

    private func success(_ device: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 64))
                .foregroundStyle(.green)
            Text("Подключено: \(device)")
                .font(.headline)
            Button("Готово") {
                controller.pairing = nil
                dismissWindow(id: Self.windowID)
            }
            .keyboardShortcut(.defaultAction)
        }
        .frame(width: 260, height: 260)
    }

    private static func format(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded(.up))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// Crisp QR code from Core Image, scaled without smoothing.
struct QRCodeImage: View {
    let text: String

    var body: some View {
        if let image = Self.render(text) {
            Image(nsImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .padding(10)
                .background(.white, in: RoundedRectangle(cornerRadius: 12))
        } else {
            Text("Не удалось построить QR-код")
        }
    }

    private static func render(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)) else { return nil }
        let context = CIContext()
        guard let cgImage = context.createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: output.extent.width, height: output.extent.height))
    }
}
