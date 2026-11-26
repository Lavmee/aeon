import CCRemoteCore
import SwiftUI

/// The permission modes as the desktop app offers them, each with what it means. Toggles, not a
/// picker: a menu's picker drops the second line. The one picked is remembered for what starts
/// next (`lastPicked`).
struct PermissionModePicker: View {
    @Binding var mode: PermissionMode

    var body: some View {
        ForEach(PermissionMode.ordered, id: \.self) { option in
            Toggle(isOn: Binding(get: { mode == option }, set: {
                guard $0 else { return }
                mode = option
                PermissionMode.lastPicked = option
            })) {
                Text(option.title)
                Text(option.meaning)
            }
        }
    }
}

extension PermissionMode {
    /// In the desktop app's order.
    static let ordered: [PermissionMode] = [.standard, .acceptEdits, .plan, .auto]

    private static let lastPickedKey = "run.mode"
    /// The mode last picked in a composer's menu: a new session starts in it, and so does a
    /// session in which nobody picked one. Only a pick counts: a plan approved to go on in
    /// another mode changes its own session.
    static var lastPicked: PermissionMode {
        get { UserDefaults.standard.string(forKey: lastPickedKey).flatMap(PermissionMode.init(rawValue:)) ?? .standard }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: lastPickedKey) }
    }

    var title: String {
        switch self {
        case .standard: "Спрашивать"
        case .acceptEdits: "Принимать правки"
        case .auto: "Авто"
        case .plan: "План"
        }
    }

    var meaning: String {
        switch self {
        case .standard: "Перед правками и командами"
        case .acceptEdits: "Спросит только про команды"
        case .plan: "Только изучает и предлагает план"
        case .auto: "Спросит только о рискованном"
        }
    }

    var symbol: String {
        switch self {
        case .standard: "hand.raised"
        case .acceptEdits: "pencil.and.outline"
        case .auto: "wand.and.stars"
        case .plan: "list.bullet.clipboard"
        }
    }
}
