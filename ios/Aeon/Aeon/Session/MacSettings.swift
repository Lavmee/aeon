import AeonCore
import Foundation

/// The settings of a session open in Claude on the Mac, as the composer shows and changes them.
/// The desktop app keeps its own: the mode goes through its switch, which from the session itself
/// only goes lower; the model and effort it lets no session change, so the phone puts its own over
/// them in each request (the mod does) and the Mac's menu goes on showing its own.
extension SessionModel {
    /// What the session's mod told; none from a mod or daemon of before.
    var macSettings: DesktopSettings? { desktop?.settings }

    /// The mode it runs in: the one just picked, until the Mac tells.
    var macMode: String? { pendingMacMode ?? macSettings?.mode }

    /// The model and effort the card shows: the ones just picked, else the phone's over the Mac's.
    var macChoice: RunChoice {
        get {
            if let pendingMacChoice { return pendingMacChoice }
            let models = macModels
            let baseline = macBaseline(in: models)
            guard let settings = macSettings, settings.isOverridden else { return baseline }
            return RunChoice(model: settings.overrideModel.map { MacModel.value(of: $0, in: models) } ?? baseline.model,
                             effort: settings.overrideEffort ?? baseline.effort)
        }
        set {
            pendingMacChoice = newValue
            overrideSend?.cancel()
            overrideSend = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled else { return }
                await self?.sendOverride(newValue)
            }
        }
    }

    /// The Mac's own menu, as a choice of the card.
    func macBaseline(in models: [ModelOption]) -> RunChoice {
        RunChoice(model: macSettings?.model.flatMap { MacModel.value(of: $0, in: models) }, effort: macSettings?.effort)
    }

    var macModels: [ModelOption] { ModelCatalog.shared.models(hostId: hostId) }

    /// Puts the session in a lower mode; a higher one is the Mac's to pick.
    func setMacMode(_ mode: PermissionMode) {
        guard let settings = macSettings, settings.setsMode, let current = macMode, mode.rawValue != current,
              MacMode.canLower(from: current, to: mode.rawValue) else { return }
        pendingMacMode = mode.rawValue
        Task {
            do {
                try await host.desktop(sessionId: sessionId, .setMode(mode.rawValue))
            } catch {
                macSettingsRefused(error.localizedDescription)
            }
        }
    }

    /// What the phone tells the Mac's mod for a choice: the model and effort that differ from its
    /// menu's, or nothing to take the phone's off.
    private func sendOverride(_ choice: RunChoice) async {
        let models = macModels
        let picked = MacModel.id(of: choice.model, in: models)
        let level = choice.level(in: models)
        let sameModel = picked == macSettings?.model
        let sameLevel = level == nil || level == macSettings?.effort
        let action: DesktopAction
        if sameModel && sameLevel {
            guard macSettings?.isOverridden == true else {
                pendingMacChoice = nil
                return
            }
            action = .override(model: nil, effort: nil, title: nil)
        } else {
            let title = [ModelChoice.shortTitle(choice.model, in: models), level.map { Effort.title($0).lowercased() }]
                .compactMap { $0 }.joined(separator: " · ")
            action = .override(model: sameModel ? nil : picked, effort: sameModel && sameLevel ? nil : level, title: title)
        }
        do {
            try await host.desktop(sessionId: sessionId, action)
        } catch {
            macSettingsRefused(error.localizedDescription)
        }
    }

    /// The Mac didn't take what was picked here: back to what it runs with, and why.
    func macSettingsRefused(_ error: String) {
        pendingMacMode = nil
        pendingMacChoice = nil
        runError = error.contains("not open")
            ? String(localized: "The session is no longer open on \(hostWord)")
            : String(localized: "\(hostWord) didn't accept it: \(error)")
    }
}

/// The desktop app's permission modes, from the one that does least without asking.
enum MacMode {
    private static let order = ["plan", "default", "acceptEdits", "auto", "bypassPermissions"]

    /// From the session itself the app goes only lower; higher, it asks the person at the Mac.
    static func canLower(from current: String, to mode: String) -> Bool {
        guard let from = order.firstIndex(of: current), let to = order.firstIndex(of: mode) else { return false }
        return to < from
    }

    static func title(_ mode: String) -> String {
        if let known = PermissionMode(rawValue: mode) { return known.title }
        return switch mode {
        case "bypassPermissions": String(localized: "Bypass Permissions")
        case "dontAsk": String(localized: "Don't Ask")
        default: mode
        }
    }
}

/// The Mac's model ids (`claude-opus-5-5`) as the card's choices, and back.
enum MacModel {
    /// The choice for a model the Mac names: its alias where the list has one (`opus`), the
    /// account's default (none) where only that stands for it, else the id as it is.
    static func value(of id: String, in models: [ModelOption]) -> String? {
        if models.contains(where: { $0.value == id }) { return id }
        if let alias = models.first(where: { !$0.isDefault && $0.resolvedModel == id }) { return alias.value }
        if models.first(where: \.isDefault)?.resolvedModel == id { return nil }
        return id
    }

    /// The id a choice stands for now: what a request names.
    static func id(of value: String?, in models: [ModelOption]) -> String? {
        models.first { $0.value == (value ?? "default") }?.resolvedModel ?? value
    }
}
