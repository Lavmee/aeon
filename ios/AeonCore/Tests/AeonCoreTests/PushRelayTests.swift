import Foundation
import Testing
@testable import AeonCore
import AeonPush

struct PushRelayTests {
    /// The vector of `seals_as_cryptokit_opens` in `daemon/src/push.rs`, sealed by Python's
    /// `cryptography`: what the Mac seals, the phone opens.
    private let sealed = "JCQkJCQkJCQkJCQknyXnYY+nepKnuxtbWsafSEEZ+2EYAXgVpV/7WR4H3PNozhGUgQugNoKH7IR4hmnuum/7DVDSmmivQaPW8zqPgaOKH52K"

    @Test func opensWhatTheMacSealed() {
        let words = PushSeal.open(sealed, key: Data(repeating: 0x42, count: 32))
        #expect(words == PushWords(title: "aeon", body: "Готово", session: "s1"))
    }

    @Test func opensNothingElse() {
        #expect(PushSeal.open(sealed, key: Data(repeating: 0x43, count: 32)) == nil, "another Mac's key")
        #expect(PushSeal.open(sealed, key: Data(repeating: 0x42, count: 16)) == nil, "not a key")
        #expect(PushSeal.open("not base64!", key: Data(repeating: 0x42, count: 32)) == nil)
        var changed = Data(base64Encoded: sealed)!
        changed[20] ^= 1
        #expect(PushSeal.open(changed.base64EncodedString(), key: Data(repeating: 0x42, count: 32)) == nil, "changed on the way")
    }

    @Test func speaksTheRelaysJSON() throws {
        let register = PushRelayClient.Register(token: "ab12", sandbox: true, hosts: ["h1"])
        let sent = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(register)) as? [String: Any])
        #expect(sent["token"] as? String == "ab12")
        #expect(sent["sandbox"] as? Bool == true)
        #expect(sent["hosts"] as? [String] == ["h1"])
        let registered = try JSONDecoder().decode(PushRelayClient.Registered.self, from: Data(#"{"handles":[{"host":"h1","handle":"hd"}],"expires":1811378089}"#.utf8))
        #expect(registered.handles.first?.handle == "hd")
        let failure = try JSONDecoder().decode(PushRelayClient.Failure.self, from: Data(#"{"error":"too many pushes; try later"}"#.utf8))
        #expect(failure.error == "too many pushes; try later")
    }

    @Test func takesOnlyAHost() {
        #expect(PushRelayClient(host: "push.example.com")?.url.absoluteString == "https://push.example.com")
        #expect(PushRelayClient(host: "push.example.com:8443")?.url.absoluteString == "https://push.example.com:8443")
        #expect(PushRelayClient(host: "") == nil, "no relay in this build")
        #expect(PushRelayClient(host: "https://push.example.com") == nil, "a URL, not a host")
    }
}
