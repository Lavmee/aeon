import AeonFFI
import Foundation

/// This phone's iroh identity and connections.
public final class RemoteNode: Sendable {
    let client: RemoteClient

    /// - Parameter secretKeyHex: the identity saved earlier, or `nil` to create one.
    public init(secretKeyHex: String?) throws {
        do {
            client = try RemoteClient(secretKeyHex: secretKeyHex)
        } catch {
            throw RemoteError.wrap(error)
        }
    }

    /// Store this in the Keychain: it is how the Mac recognizes the phone.
    public var secretKeyHex: String { client.secretKeyHex() }

    public var endpointId: String { client.endpointId() }

    public func host(_ hostId: String) -> RemoteHost {
        RemoteHost(client: client, hostId: hostId)
    }

    /// Exchanges the QR code's one-time token for a place on the Mac's device list.
    /// - Parameter kind: what this app is to the Mac: `mac` for the Mac app; a phone says nothing.
    /// - Returns: the Mac's name.
    public func pair(_ link: PairingLink, deviceName: String, kind: String? = nil) async throws -> String {
        let stream = try await host(link.hostId).open(.pair(token: link.token, deviceName: deviceName, kind: kind))
        defer { stream.cancel() }
        switch try await stream.next() {
        case .paired(let hostName): return hostName
        case .error(let message): throw RemoteError(message)
        default: throw RemoteError("Unexpected answer from the host")
        }
    }

    /// Drops the connections from before the app last slept (iOS suspended it, the Mac was
    /// asleep): the computers have given up on them. One dialed since stays, so the call may come
    /// after the requests that follow the sleep: the node notices a sleep by itself before a
    /// request takes a connection.
    public func resetConnections() async {
        await client.resetConnections()
    }

    public func networkChanged() async {
        await client.networkChanged()
    }
}
