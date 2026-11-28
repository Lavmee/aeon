import AeonCore
import SwiftUI

/// First screen: pair with a Mac by scanning the QR code it shows, or pasting its link; a server
/// shows the same code in a terminal.
struct PairingView: View {
    /// Called once paired: a sheet adding another Mac closes then.
    var onPaired: (() -> Void)?
    @Environment(AppModel.self) private var model
    @State private var isScanning = false
    @State private var isPairing = false
    @State private var errorMessage: String?

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                PairingIllustration()
                    .frame(width: 240, height: 150)
                    .padding(.top, 40)
                Text("Connect Your Mac")
                    .font(.title.bold())
                    .foregroundStyle(.ink)
                    .padding(.top, 36)
                Text("Manage Claude Code sessions from your iPhone. The connection is direct and encrypted.")
                    .font(.body)
                    .foregroundStyle(.inkSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
                    .padding(.top, 8)
                steps
                    .padding(.top, 36)
                Text("A Linux server shows the same code in its terminal: aeond pair.")
                    .font(.footnote)
                    .foregroundStyle(.inkSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 12)
                if let errorMessage {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.errorInk)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.dangerSoft, in: .rect(cornerRadius: 16, style: .continuous))
                        .padding(.top, 16)
                }
            }
            .padding(.horizontal, 20)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                Button {
                    isScanning = true
                } label: {
                    HStack(spacing: 8) {
                        if isPairing {
                            ProgressView()
                                .tint(.white)
                                .accessibilityLabel("Connecting…")
                        } else {
                            Image(systemName: "qrcode.viewfinder")
                            Text("Scan QR Code")
                        }
                    }
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(.accentFill, in: .capsule)
                    .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .disabled(!QRScannerView.isAvailable || isPairing)
                .opacity(QRScannerView.isAvailable ? 1 : 0.5)

                Button("Paste Link") { pasteLink() }
                    .font(.body.weight(.medium))
                    .foregroundStyle(.accent)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .disabled(isPairing)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
            .background(.chatPage)
        }
        .background(.chatPage)
        .sheet(isPresented: $isScanning) {
            QRScannerSheet { code in
                isScanning = false
                take(code)
            }
        }
    }

    /// What to do on the Mac, in three steps.
    private var steps: some View {
        VStack(alignment: .leading, spacing: 14) {
            step(1, "Open Aeon in the menu bar on your Mac")
            step(2, "Choose “Pair a Phone…”")
            step(3, "Point the camera at the QR code")
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.surface, in: .rect(cornerRadius: 22, style: .continuous))
    }

    private func step(_ number: Int, _ text: LocalizedStringKey) -> some View {
        HStack(spacing: 12) {
            Text("\(number)")
                .font(.footnote.weight(.bold))
                .foregroundStyle(.accent)
                .frame(width: 26, height: 26)
                .background(.accentSoft, in: .circle)
                .accessibilityHidden(true)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.ink)
        }
        .accessibilityElement(children: .combine)
    }

    /// The link the Mac shows under its QR code, from the clipboard.
    private func pasteLink() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            errorMessage = String(localized: "There's no link on the clipboard. Copy it from under the QR code on the Mac or in the server's terminal.")
            return
        }
        take(text)
    }

    private func take(_ text: String) {
        guard let link = PairingLink(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            errorMessage = String(localized: "That's not a pairing link. It starts with aeon://pair.")
            return
        }
        Task { await pair(link) }
    }

    private func pair(_ link: PairingLink) async {
        guard !isPairing else { return }
        isPairing = true
        errorMessage = nil
        do {
            try await model.pair(link, deviceName: DeviceName.current)
            onPaired?()
        } catch {
            errorMessage = error.localizedDescription
        }
        isPairing = false
    }
}

/// The Mac and the iPhone, a locked line between them: the link is direct and encrypted.
private struct PairingIllustration: View {
    var body: some View {
        Canvas { context, size in
            let scale = min(size.width / 240, size.height / 150)
            context.scaleBy(x: scale, y: scale)
            let line = GraphicsContext.Shading.color(.inkSecondary)
            let surface = GraphicsContext.Shading.color(.surface)
            let page = GraphicsContext.Shading.color(.chatPage)
            let stroke = StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)

            // The Mac: its screen, a QR code on it, and its base.
            let screen = Path(roundedRect: CGRect(x: 24, y: 22, width: 122, height: 80), cornerRadius: 9)
            context.fill(screen, with: surface)
            context.stroke(screen, with: line, style: stroke)
            context.fill(Path(roundedRect: CGRect(x: 34, y: 32, width: 102, height: 60), cornerRadius: 4), with: page)
            var code = Path()
            for rect in [CGRect(x: 66, y: 43, width: 11, height: 11), CGRect(x: 93, y: 43, width: 11, height: 11), CGRect(x: 66, y: 70, width: 11, height: 11)] {
                code.addRoundedRect(in: rect, cornerSize: CGSize(width: 2, height: 2))
            }
            for rect in [CGRect(x: 93, y: 70, width: 4, height: 4), CGRect(x: 100, y: 77, width: 4, height: 4), CGRect(x: 84, y: 58, width: 4, height: 4)] {
                code.addRect(rect)
            }
            context.stroke(code, with: .color(Color.inkSecondary.opacity(0.7)), style: stroke)
            var base = Path()
            base.move(to: CGPoint(x: 10, y: 110))
            base.addLine(to: CGPoint(x: 160, y: 110))
            base.addQuadCurve(to: CGPoint(x: 157, y: 116), control: CGPoint(x: 160, y: 116))
            base.addLine(to: CGPoint(x: 13, y: 116))
            base.addQuadCurve(to: CGPoint(x: 10, y: 110), control: CGPoint(x: 10, y: 116))
            base.closeSubpath()
            context.fill(base, with: surface)
            context.stroke(base, with: line, style: stroke)

            // The iPhone.
            let phone = Path(roundedRect: CGRect(x: 176, y: 40, width: 46, height: 88), cornerRadius: 11)
            context.fill(phone, with: surface)
            context.stroke(phone, with: line, style: stroke)
            context.fill(Path(roundedRect: CGRect(x: 192, y: 47, width: 14, height: 4), cornerRadius: 2), with: .color(Color.inkSecondary.opacity(0.5)))

            // The link, and its lock.
            var link = Path()
            link.move(to: CGPoint(x: 146, y: 62))
            link.addCurve(to: CGPoint(x: 176, y: 82), control1: CGPoint(x: 158, y: 62), control2: CGPoint(x: 164, y: 80))
            context.stroke(link, with: .color(.accent), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [3, 5]))
            context.fill(Path(ellipseIn: CGRect(x: 149, y: 60, width: 24, height: 24)), with: .color(.accentFill))
            context.fill(Path(roundedRect: CGRect(x: 155.5, y: 71, width: 11, height: 8), cornerRadius: 2), with: .color(.white))
            var shackle = Path()
            shackle.move(to: CGPoint(x: 157.6, y: 71))
            shackle.addLine(to: CGPoint(x: 157.6, y: 68.6))
            shackle.addCurve(to: CGPoint(x: 164.4, y: 68.6), control1: CGPoint(x: 157.6, y: 64.1), control2: CGPoint(x: 164.4, y: 64.1))
            shackle.addLine(to: CGPoint(x: 164.4, y: 71))
            context.stroke(shackle, with: .color(.white), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
        }
        .accessibilityHidden(true)
    }
}
