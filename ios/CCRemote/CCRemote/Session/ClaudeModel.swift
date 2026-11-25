import Foundation

/// Which model Claude Code runs with; `standard` leaves the choice to the Mac's settings.
enum ClaudeModel: String, CaseIterable, Hashable {
    case standard
    case opus
    case sonnet
    case haiku

    var title: String {
        switch self {
        case .standard: "Модель по умолчанию"
        case .opus: "Opus"
        case .sonnet: "Sonnet"
        case .haiku: "Haiku"
        }
    }

    /// In the model menu, under its `Модель` heading.
    var pickerTitle: String {
        self == .standard ? "По умолчанию" : title
    }

    var shortTitle: String {
        self == .standard ? "Модель" : title
    }

    /// The value for `claude --model`, an alias the CLI resolves to the latest version.
    var cliValue: String? {
        self == .standard ? nil : rawValue
    }
}
