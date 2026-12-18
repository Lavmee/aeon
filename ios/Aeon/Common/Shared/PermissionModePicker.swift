import AeonCore
import SwiftUI

/// The permission modes an agent offers, in its own menu's order, each with what it means.
/// Toggles, not a picker: a menu's picker drops the second line. The one picked is remembered for
/// what starts next (`AgentMode.lastPicked`).
struct PermissionModePicker: View {
    let agent: AgentInfo
    @Binding var mode: String?

    var body: some View {
        ForEach(agent.offeredModes) { option in
            Toggle(isOn: Binding(get: { mode == option.id }, set: {
                guard $0 else { return }
                mode = option.id
                AgentMode.lastPicked = option.id
            })) {
                Text(agent.name(of: option))
                if let meaning = agent.meaning(of: option) { Text(meaning) }
            }
        }
    }
}

extension AgentMode {
    private static let lastPickedKey = "run.mode"
    /// The mode last picked in a composer's menu, of whatever agent. Only a pick counts: a plan
    /// approved to go on in another mode changes its own session.
    static var lastPicked: String? {
        get { UserDefaults.standard.string(forKey: lastPickedKey) }
        set { UserDefaults.standard.set(newValue, forKey: lastPickedKey) }
    }

    /// What a new session of `agent` starts in, and a session in which nobody picked one.
    static func lastPicked(in agent: AgentInfo?) -> String? {
        starting(from: lastPicked, of: agent)
    }

    /// The mode a run of `agent` starts in for one `picked`: that one, where the agent offers it;
    /// else the one the agent starts sessions in, or its that asks before edits and commands.
    /// Without the agent's modes, `picked`.
    static func starting(from picked: String?, of agent: AgentInfo?) -> String? {
        guard let agent else { return picked }
        if let picked, agent.mode(picked)?.offered == true { return picked }
        if let first = agent.defaultMode, agent.mode(first)?.offered == true { return first }
        return agent.mode(of: .ask)?.id ?? agent.offeredModes.first?.id
    }

    /// The app's word for the mode; the agent's own for a kind the app doesn't know.
    var name: String {
        switch kind {
        case .ask: String(localized: "Ask")
        case .acceptEdits: String(localized: "Accept Edits")
        case .auto: String(localized: "Auto")
        case .plan: String(localized: "Plan")
        case .bypass: String(localized: "Bypass Permissions")
        case .dontAsk: String(localized: "Don't Ask")
        case .other: title
        }
    }

    /// What it does, as the menu says under its name.
    var meaning: String? {
        switch kind {
        case .ask: String(localized: "Before edits and commands")
        case .acceptEdits: String(localized: "Asks only about commands")
        case .plan: String(localized: "Only explores and proposes a plan")
        case .auto: String(localized: "Asks only about risky actions")
        case .bypass, .dontAsk, .other: description
        }
    }
}

extension AgentInfo {
    /// The app has words of its own, in every language, for Claude Code's modes. Another agent's
    /// are named as its own window names them, which the person knows them by there.
    private var namesModesItself: Bool { id != "claude" }

    /// What one of its modes is called.
    func name(of mode: AgentMode) -> String {
        if id == "codex" {
            switch mode.id {
            case "configured": return String(localized: "Default")
            case "read-only": return String(localized: "Read Only")
            case "workspace-write": return String(localized: "Workspace Write")
            default: break
            }
        }
        return namesModesItself ? mode.title : mode.name
    }

    /// What one of its modes does, as the menu says under its name.
    func meaning(of mode: AgentMode) -> String? {
        namesModesItself ? mode.description : mode.meaning
    }

    /// The name of one of its modes, or the id the agent gave for a mode it doesn't list.
    func modeName(_ id: String) -> String {
        mode(id).map(name(of:)) ?? id
    }
}
