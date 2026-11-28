import Foundation

/// The push relay this build registers with, for the app from the App Store: Macs push to this
/// phone through it with no APNs key of their own. Its API mirrors `proto/src/push.rs`; the phone
/// asks only for handles, one per Mac, and takes them back.
public struct PushRelayClient: Sendable {
    public let url: URL

    /// `push.example.com`, or with a port; nil for anything that isn't a host.
    public init?(host: String) {
        guard !host.isEmpty, !host.contains("/"), let url = URL(string: "https://\(host)"), url.host() != nil else { return nil }
        self.url = url
    }

    /// Handles of this phone's token for each Mac, by the Mac's endpoint id.
    public func register(token: String, sandbox: Bool, hosts: [String]) async throws -> [String: String] {
        let data = try await post("v1/register", Register(token: token, sandbox: sandbox, hosts: hosts))
        let registered = try JSONDecoder().decode(Registered.self, from: data)
        return Dictionary(registered.handles.map { ($0.host.lowercased(), $0.handle) }, uniquingKeysWith: { _, last in last })
    }

    /// Stops the handle, and every one made before it for this phone and that Mac.
    public func revoke(handle: String) async throws {
        _ = try await post("v1/revoke", Revoke(handle: handle))
    }

    private func post(_ path: String, _ body: some Encodable) async throws -> Data {
        var request = URLRequest(url: url.appending(path: path), timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let reason = (try? JSONDecoder().decode(Failure.self, from: data))?.error ?? "HTTP \(status)"
            throw RemoteError(reason)
        }
        return data
    }

    struct Register: Encodable {
        let token: String
        let sandbox: Bool
        let hosts: [String]
    }

    struct Registered: Decodable {
        struct Handle: Decodable {
            let host: String
            let handle: String
        }

        let handles: [Handle]
        /// Seconds since 1970.
        let expires: Double
    }

    struct Revoke: Encodable {
        let handle: String
    }

    struct Failure: Decodable {
        let error: String
    }
}
