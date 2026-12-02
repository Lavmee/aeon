import AeonFFI
import Foundation

/// One protocol stream with typed frames.
final class FrameStream: Sendable {
    private let stream: RemoteStream

    init(_ stream: RemoteStream) {
        self.stream = stream
    }

    /// The next frame, or `nil` once the Mac has closed the stream.
    func next() async throws -> Response? {
        let text: String?
        do {
            text = try await stream.next()
        } catch {
            throw RemoteError.wrap(error)
        }
        guard let text else { return nil }
        let data = Data(text.utf8)
        // Most frames of a session are its lines: those skip the decoder of the rest.
        if let record = Response.record(fromFrame: data) {
            return record
        }
        return try JSONDecoder().decode(Response.self, from: data)
    }

    /// A frame of the client's on an open run.
    func send(_ input: RunInput) async throws {
        try await send(frame: input)
    }

    /// A frame of the client's on an open subscription.
    func send(_ input: SubscribeInput) async throws {
        try await send(frame: input)
    }

    private func send(frame input: some Encodable) async throws {
        let data = try JSONEncoder().encode(input)
        do {
            try await stream.send(json: String(decoding: data, as: UTF8.self))
        } catch {
            throw RemoteError.wrap(error)
        }
    }

    /// Closes our side of the stream; the Mac winds down what it was doing.
    func finish() async {
        try? await stream.finish()
    }

    /// Stops reading right away. Safe from any thread.
    func cancel() {
        stream.cancel()
    }
}
