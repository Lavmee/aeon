import AeonCore
import SwiftUI

/// The slash commands of each agent's folder on each Mac, as the Mac last listed them: the
/// composer's menu has them at once, and the Mac is asked again when a session there opens.
@MainActor @Observable
final class CommandCatalog {
    static let shared = CommandCatalog()

    private var lists: [String: [SlashCommand]] = [:]
    /// When each list was last asked for: a session opened again soon after doesn't ask again.
    @ObservationIgnored private var asked: [String: Date] = [:]

    /// What a session of `agent` (none: the Mac's first) in `cwd` can run; none until the Mac has
    /// told.
    func commands(hostId: String, cwd: String?, agent: String? = nil) -> [SlashCommand] {
        cwd.flatMap { lists[Self.key(hostId, agent, $0)] } ?? []
    }

    /// Asks the Mac for the folder's commands, unless it was asked a minute ago.
    func refresh(hostId: String, cwd: String, agent: String? = nil, host: RemoteHost) async {
        let key = Self.key(hostId, agent, cwd)
        if let last = asked[key], Date.now.timeIntervalSince(last) < 60 { return }
        asked[key] = .now
        do {
            let list = try await host.commands(cwd: cwd, agent: agent)
            if lists[key] != list { lists[key] = list }
        } catch {
            // Asked again next time.
            asked[key] = nil
        }
    }

    private static func key(_ hostId: String, _ agent: String?, _ cwd: String) -> String {
        "\(hostId)\n\(agent ?? "")\n\(cwd)"
    }
}

/// What the menu offers for what is written.
enum SlashQuery {
    /// The name written after a slash at the start, while it is being written: `/rev` is `rev`,
    /// `/` is empty. None once a space follows (the arguments), and for a path such as `/Users/…`.
    static func name(in text: String) -> String? {
        guard text.hasPrefix("/") else { return nil }
        let rest = text.dropFirst()
        guard !rest.contains(where: { $0.isWhitespace || $0 == "/" }) else { return nil }
        return String(rest)
    }

    /// The commands whose name has what was written: first those it starts, then those where a
    /// part of the name starts with it (`review` in `engineering:code-review`), then the rest
    /// that have it, each in Claude Code's order.
    static func matches(_ query: String, in commands: [SlashCommand]) -> [SlashCommand] {
        guard !query.isEmpty else { return commands }
        var starts: [SlashCommand] = []
        var parts: [SlashCommand] = []
        var inside: [SlashCommand] = []
        for command in commands {
            let name = command.name
            if name.range(of: query, options: [.caseInsensitive, .anchored]) != nil {
                starts.append(command)
            } else if name.split(whereSeparator: { ":-_".contains($0) }).contains(where: {
                $0.range(of: query, options: [.caseInsensitive, .anchored]) != nil
            }) {
                parts.append(command)
            } else if name.range(of: query, options: .caseInsensitive) != nil {
                inside.append(command)
            }
        }
        return starts + parts + inside
    }
}

/// Over the composer while a command's name is written: the session's commands that have it, a
/// tap writes one into the field for its arguments.
struct SlashCommandMenu: View {
    let commands: [SlashCommand]
    let query: String
    let onPick: (SlashCommand) -> Void

    /// One line of the name and one of what it does.
    private static let rowHeight: CGFloat = 54
    /// Five rows show; more scroll.
    private static let visibleRows = 5

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(commands) { command in
                    Button { onPick(command) } label: { row(command) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("/\(command.name)")
                        .accessibilityValue(command.description)
                        .accessibilityHint("Inserts it into the field")
                }
            }
            .padding(.vertical, 6)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.automatic)
        // A height of its own: the composer is the chat's accessory, and its height is measured.
        .frame(height: CGFloat(min(commands.count, Self.visibleRows)) * Self.rowHeight + 12
            + (commands.count > Self.visibleRows ? Self.rowHeight / 2 : 0))
        .background(.surface, in: .rect(cornerRadius: 22, style: .continuous))
        .clipShape(.rect(cornerRadius: 22, style: .continuous))
        .padding(.horizontal, ComposerMetrics.inset)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Commands")
    }

    private func row(_ command: SlashCommand) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                // A plugin's name comes first and is long: the command's own, at the end, stays.
                Text(Highlight.text("/\(command.name)", query))
                    .font(.body.weight(.medium))
                    .foregroundStyle(.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let hint = command.argumentHint {
                    Text(hint)
                        .font(.subheadline)
                        .foregroundStyle(.inkFaint)
                        .lineLimit(1)
                }
            }
            if !command.description.isEmpty {
                Text(command.description)
                    .font(.footnote)
                    .foregroundStyle(.inkSecondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, minHeight: Self.rowHeight, maxHeight: Self.rowHeight, alignment: .leading)
        .padding(.horizontal, 16)
        .contentShape(.rect)
    }
}
