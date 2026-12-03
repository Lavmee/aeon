import Foundation

/// An agent's run on the Mac. Iterate `events()` once; answer its permission requests with
/// `RemoteHost.reply`; call `finish()` when no more messages will follow.
public final class RunChannel: Sendable {
    private let stream: FrameStream

    init(stream: FrameStream) {
        self.stream = stream
    }

    public func events() -> AsyncThrowingStream<RunEvent, any Error> {
        let stream = self.stream
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await withTaskCancellationHandler {
                        while let frame = try await stream.next() {
                            switch frame {
                            case .runEvent(let event):
                                continuation.yield(event)
                            case .permissionRequest(let request):
                                continuation.yield(.permission(request))
                            case .messageSent(let id):
                                continuation.yield(.messageSent(id: id))
                            case .permissionResolved(let id):
                                continuation.yield(.permissionResolved(requestId: id))
                            case .error(let message):
                                continuation.yield(.failure(message))
                            case .runFinished(let sessionId, let exitCode):
                                continuation.yield(.finished(sessionId: sessionId, exitCode: exitCode))
                            default:
                                break
                            }
                        }
                    } onCancel: {
                        stream.cancel()
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// A follow-up message in the same run.
    /// A message for the run; during a turn it waits on the Mac until the turn ends, and `id`
    /// takes it back or changes it meanwhile (`RemoteHost.withdrawMessage`).
    public func send(_ text: String, id: String? = nil) async throws {
        try await stream.send(.message(text: text, id: id))
    }

    /// Stops the current turn.
    public func interrupt() async throws {
        try await stream.send(.interrupt)
    }

    /// No more input: Claude finishes the current turn and exits.
    public func finish() async {
        await stream.finish()
    }

    public func cancel() {
        stream.cancel()
    }
}
