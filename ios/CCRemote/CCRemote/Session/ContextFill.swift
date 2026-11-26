import CCRemoteCore
import Foundation

/// How full the session's context window is, for its panel: what Claude's last answer was given
/// against the model's window, and what fills it when the Mac measured that.
struct ContextFill: Equatable {
    /// None until Claude answers after the session started or was compacted.
    let tokens: Int?
    let window: Int
    /// The Mac's estimate of the fixed parts; the conversation is the rest of `tokens`.
    let parts: ContextParts?

    /// Past this share Claude Code soon compacts the conversation on its own.
    static let nearlyFull = 85

    /// `62`: a whole percentage, at most 100.
    var percent: Int? {
        tokens.map { min(100, Int((Double($0) / Double(max(window, 1)) * 100).rounded())) }
    }

    var isNearlyFull: Bool { (percent ?? 0) >= Self.nearlyFull }

    /// From 0 to 1, for the bar.
    var fraction: Double {
        tokens.map { min(1, Double($0) / Double(max(window, 1))) } ?? 0
    }

    /// The window by part, adding up to it: the system prompt and the tools as the Mac estimated
    /// them, the conversation as the rest of what the last answer was given, and what is free.
    var breakdown: Breakdown? {
        guard let tokens, let parts else { return nil }
        let system = min(parts.system, tokens)
        let tools = min(parts.tools, tokens - system)
        return Breakdown(system: system, tools: tools, messages: tokens - system - tools, free: max(0, window - tokens))
    }

    struct Breakdown: Equatable {
        let system: Int
        let tools: Int
        let messages: Int
        let free: Int
    }

    /// `124 тыс. из 200 тыс. токенов`.
    var usedText: String? {
        tokens.map { "\(Self.amount($0)) из \(Self.amount(window)) токенов" }
    }

    /// `850`, `3 тыс.`, `124 тыс.`, `1 млн`, `1,2 млн`.
    static func amount(_ tokens: Int) -> String {
        if tokens < 1000 { return "\(tokens)" }
        if tokens < 999_500 { return "\(Int((Double(tokens) / 1000).rounded())) тыс." }
        let millions = (Double(tokens) / 1_000_000 * 10).rounded() / 10
        return "\(millions.formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "ru_RU")))) млн"
    }

    /// The window Claude runs with when the Mac hasn't said: the transcript names the model but not
    /// its window, and a conversation that ever held more than the usual 200 thousand had a million.
    static func guessedWindow(mostTokens: Int) -> Int {
        mostTokens > 200_000 ? 1_000_000 : 200_000
    }
}
