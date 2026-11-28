import CryptoKit
import Foundation

/// What a push that came through the push relay says, as the Mac sealed it for this phone.
public struct PushWords: Decodable, Sendable, Equatable {
    public let title: String
    public let body: String
    /// The session it opens; empty for a test push.
    public let session: String

    public init(title: String, body: String, session: String) {
        self.title = title
        self.body = body
        self.session = session
    }
}

/// The Mac seals a push's words with the key this phone gave it (ChaCha20-Poly1305: nonce,
/// ciphertext and tag in base64, `seal` in `daemon/src/push.rs`), so the relay carries them
/// without reading them, and nobody else can put words on this phone's screen.
public enum PushSeal {
    /// The words, or nil when the key doesn't open them: another key, or nothing sealed.
    public static func open(_ sealed: String, key: Data) -> PushWords? {
        guard key.count == 32,
              let combined = Data(base64Encoded: sealed),
              let box = try? ChaChaPoly.SealedBox(combined: combined),
              let words = try? ChaChaPoly.open(box, using: SymmetricKey(data: key))
        else { return nil }
        return try? JSONDecoder().decode(PushWords.self, from: words)
    }
}
