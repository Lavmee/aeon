import AeonCore
import Foundation

/// How full the session's context window is, for its panel: what Claude's last answer was given
/// against the model's window, and what fills it.
struct ContextFill: Equatable {
    /// None until Claude answers after the session started or was compacted.
    let tokens: Int?
    let window: Int
    /// The system prompt and the tools; the conversation is the rest of `tokens`.
    let base: ContextBase?
    /// Where Claude Code compacts the conversation on its own, as the Mac's Claude says; none
    /// while it doesn't say or doesn't compact by itself.
    var compactAt: Int? = nil

    /// Past this share of the window Claude Code soon compacts the conversation on its own, unless
    /// it says where it does.
    static let nearlyFull = 85
    /// Past this share of where Claude Code says it compacts, it soon does.
    static let nearlyCompacting = 0.9

    /// `62`: a whole percentage, at most 100.
    var percent: Int? {
        tokens.map { min(100, Int((Double($0) / Double(max(window, 1)) * 100).rounded())) }
    }

    var isNearlyFull: Bool {
        guard let tokens else { return false }
        if let compactAt {
            return Double(tokens) >= Double(compactAt) * Self.nearlyCompacting
        }
        return (percent ?? 0) >= Self.nearlyFull
    }

    /// Where Claude Code compacts on its own, from 0 to 1 of the bar; none when it doesn't say, or
    /// compacts only with a full window.
    var compactFraction: Double? {
        compactAt.flatMap { $0 < window ? Double($0) / Double(max(window, 1)) : nil }
    }

    /// `Compacts at 400K`.
    var compactsText: String? {
        compactAt.map { String(localized: "Compacts at \(Self.amount($0))") }
    }

    /// From 0 to 1, for the bar.
    var fraction: Double {
        tokens.map { min(1, Double($0) / Double(max(window, 1))) } ?? 0
    }

    /// The window by part, adding up to it: the system prompt and the tools as the Mac estimated
    /// them, the conversation as the rest of what the last answer was given, and what is free.
    var breakdown: Breakdown? {
        guard let tokens, let base else { return nil }
        let system = min(base.system, tokens)
        let tools = min(base.tools, tokens - system)
        return Breakdown(system: system, tools: tools, messages: tokens - system - tools, free: max(0, window - tokens))
    }

    struct Breakdown: Equatable {
        let system: Int
        let tools: Int
        let messages: Int
        let free: Int
    }

    /// `124K of 200K tokens`.
    var usedText: String? {
        tokens.map { String(localized: "\(Self.amount($0)) of \(Self.amount(window)) tokens") }
    }

    /// `850`, `3K`, `124K`, `1M`, `1.2M`, the fraction written as the person's locale writes it.
    static func amount(_ tokens: Int) -> String {
        if tokens < 1000 { return "\(tokens)" }
        if tokens < 999_500 { return String(localized: "\(Int((Double(tokens) / 1000).rounded()))K") }
        let millions = (Double(tokens) / 1_000_000 * 10).rounded() / 10
        return String(localized: "\(millions.formatted(.number.precision(.fractionLength(0...1))))M")
    }

    /// The window Claude runs with when the Mac hasn't said: the transcript names the model but not
    /// its window, and a conversation that ever held more than the usual 200 thousand had a million.
    static func guessedWindow(mostTokens: Int) -> Int {
        mostTokens > 200_000 ? 1_000_000 : 200_000
    }
}
