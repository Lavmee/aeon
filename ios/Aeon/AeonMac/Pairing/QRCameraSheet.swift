import AVFoundation
import AppKit
import SwiftUI
import Vision

/// The pairing QR code through the Mac's camera, for when the link can't be copied over from the
/// other computer: what the camera sees, and the first `aeon://` code in it is the link. VisionKit's
/// scanner, which the iPhone uses, is iOS only; here the camera's frames go to Vision.
struct QRCameraSheet: View {
    let onCode: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var state = CameraState.starting
    @State private var capture: QRCapture?

    private enum CameraState {
        case starting, running, denied, unavailable
    }

    var body: some View {
        VStack(spacing: 14) {
            Text("Point the camera at the QR code")
                .font(.headline)
            ZStack {
                Color.black
                switch state {
                case .starting:
                    ProgressView()
                        .controlSize(.small)
                case .running:
                    if let capture {
                        CameraPreview(session: capture.session)
                    }
                case .denied:
                    VStack(spacing: 8) {
                        Text("Aeon can't use the camera")
                            .font(.headline)
                        Text("Allow it in System Settings › Privacy & Security › Camera.")
                            .multilineTextAlignment(.center)
                        Button("Open System Settings") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .padding(.top, 4)
                    }
                    .foregroundStyle(.white)
                    .padding(24)
                case .unavailable:
                    Text("This Mac has no camera")
                        .font(.headline)
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 480, height: 320)
            .clipShape(.rect(cornerRadius: 14, style: .continuous))
            Text("On a Mac: Aeon in the menu bar → “Pair a Phone…”. On a server: aeond pair.")
                .font(.subheadline)
                .foregroundStyle(.inkSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .task { await scan() }
        .onDisappear { capture?.stop() }
    }

    /// Asks for the camera if it hasn't been, starts it, and hands over the first link it sees.
    private func scan() async {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                state = .denied
                return
            }
        default:
            state = .denied
            return
        }
        let capture = QRCapture()
        self.capture = capture
        guard await capture.start() else {
            state = .unavailable
            return
        }
        state = .running
        // Ends with the sheet: the stream finishes as its task is cancelled.
        for await code in capture.codes {
            capture.stop()
            onCode(code)
            dismiss()
            return
        }
    }
}

/// The camera's side, off the main thread: the session, and Vision looking for a QR code in a
/// frame a few times a second, not in every one.
private final class QRCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    let codes: AsyncStream<String>
    private let found: AsyncStream<String>.Continuation
    private let queue = DispatchQueue(label: "tech.annexflow.aeon.qr-camera")
    /// When a frame was last looked at; only touched on `queue`.
    private var lookedAt = Date.distantPast

    override init() {
        (codes, found) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        super.init()
    }

    /// Starts the Mac's camera; false when it has none, or it can't be had.
    func start() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard let device = AVCaptureDevice.default(for: .video),
                      let input = try? AVCaptureDeviceInput(device: device),
                      session.canAddInput(input) else {
                    continuation.resume(returning: false)
                    return
                }
                let output = AVCaptureVideoDataOutput()
                output.alwaysDiscardsLateVideoFrames = true
                output.setSampleBufferDelegate(self, queue: queue)
                session.beginConfiguration()
                session.addInput(input)
                if session.canAddOutput(output) {
                    session.addOutput(output)
                }
                session.commitConfiguration()
                // It blocks until the camera runs: never on the main thread.
                session.startRunning()
                continuation.resume(returning: true)
            }
        }
    }

    func stop() {
        found.finish()
        queue.async { [self] in session.stopRunning() }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard Date.now.timeIntervalSince(lookedAt) > 0.25, let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lookedAt = .now
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try? VNImageRequestHandler(cvPixelBuffer: pixels).perform([request])
        if let link = request.results?.lazy.compactMap(\.payloadStringValue).first(where: { $0.hasPrefix("aeon://") }) {
            found.yield(link)
        }
    }
}

/// What the camera sees, filling its frame.
private struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        view.layer = layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
