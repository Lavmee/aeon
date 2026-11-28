import AeonCore
import SwiftUI

/// One step of Claude's, all of it: how it went and when, what it ran or worked on, with a copy
/// button, and what came out, the end first: its pictures, then its text.
struct StepSheet: View {
    let detail: ToolDetail
    @Environment(SessionModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    /// A picture of the result, over the whole screen.
    @State private var shownPicture: PictureKey?
    @State private var showsAllOutput = false
    @State private var copied = false

    /// The end of the output, as a terminal shows it.
    private static let tailLines = 40

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    statusRow
                    inputCard
                    pictures
                    output
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Text("Done")
                            .fontWeight(.semibold)
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.accentFill)
                }
            }
        }
        .presentationDragIndicator(.visible)
        .fullScreenCover(item: $shownPicture) { key in
            PictureViewer(key: key, host: model.pictureHost)
        }
    }

    private var kind: ToolSummary.Kind { ToolSummary.kind(of: detail.tool) }

    private var title: String {
        switch kind {
        case .command: String(localized: "Command")
        // Not "Edit" alone: that key is the button that edits a waiting message, whose Russian differs.
        case .edit: String(localized: "File Edit")
        case .read: String(localized: "File")
        case .search: String(localized: "Search")
        case .web: String(localized: "Page")
        case .agent: String(localized: "Agent")
        case .plan: String(localized: "Plan")
        case .other: ToolSummary.displayName(tool: detail.tool)
        }
    }

    // MARK: How it went

    private var statusRow: some View {
        HStack(spacing: 8) {
            switch detail.state {
            case .running:
                WorkingDot(size: 11, column: 20)
                Text("Running…")
                    .foregroundStyle(.inkSecondary)
            case .done:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.success)
                Text(doneText)
                    .fontWeight(.medium)
                    .foregroundStyle(.successInk)
            case .failed:
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.danger)
                Text(kind == .command ? "Exited with an error" : "Error")
                    .fontWeight(.medium)
                    .foregroundStyle(.dangerInk)
            }
            Spacer(minLength: 8)
            if let startedAt = detail.startedAt {
                Text(startedAt, format: .dateTime.hour().minute())
                    .foregroundStyle(.inkSecondary)
            }
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }

    private var doneText: String {
        // Under a second says nothing.
        let time = detail.duration.flatMap { $0 >= .seconds(1) ? $0.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2)) : nil }
        if kind == .command {
            return time.map { String(localized: "Completed in \($0)") } ?? String(localized: "Command completed")
        }
        return time.map { String(localized: "Done in \($0)") } ?? String(localized: "Done")
    }

    // MARK: What it ran

    private var mainText: String {
        let input = detail.input
        if kind == .command, let command = input["command"]?.string { return command }
        return ToolSummary.text(tool: detail.tool, input: input, cwd: detail.cwd)
    }

    @ViewBuilder
    private var inputCard: some View {
        let input = detail.input
        VStack(alignment: .leading, spacing: 10) {
            if !mainText.isEmpty {
                Text(verbatim: mainText)
                    .font(.system(size: 15, design: .monospaced))
                    .foregroundStyle(.ink)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let hunks = FileEdit.hunks(tool: detail.tool, input: input) {
                let lines = hunks.flatMap(\.lines).filter { $0.kind != .kept }
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.prefix(200).enumerated()), id: \.offset) { _, line in
                        Text((line.kind == .added ? "+ " : "− ") + line.text)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.ink)
                            .padding(.horizontal, 8)
                            .frame(maxWidth: .infinity, minHeight: 19, alignment: .leading)
                            .background(Rectangle().fill(line.kind == .added ? Color.diffAdded : Color.diffRemoved))
                    }
                }
                .clipShape(.rect(cornerRadius: 10, style: .continuous))
            } else if kind != .command, let fields = input.object {
                // What else it was given, besides what the line above says.
                ForEach(fields.keys.sorted().filter { fields[$0]?.string != mainText }, id: \.self) { key in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(key)
                            .font(.caption)
                            .foregroundStyle(.inkSecondary)
                        Text(verbatim: String(Self.text(of: fields[key] ?? .null).prefix(4_000)))
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(.ink)
                            .textSelection(.enabled)
                    }
                }
            }
            HStack(spacing: 12) {
                if let description = input["description"]?.string, kind == .command {
                    Text(description)
                        .font(.footnote)
                        .foregroundStyle(.inkSecondary)
                }
                Spacer(minLength: 0)
                if !mainText.isEmpty {
                    Button {
                        UIPasteboard.general.string = mainText
                        copied = true
                    } label: {
                        Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.ink)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 32)
                            .background(.fillMuted, in: .capsule)
                    }
                    .buttonStyle(.plain)
                    .sensoryFeedback(.success, trigger: copied)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(.surface, in: .rect(cornerRadius: 18, style: .continuous))
    }

    // MARK: What came out

    /// A screenshot, a picture read: whole, at their proportions; a tap opens one to zoom.
    @ViewBuilder
    private var pictures: some View {
        if !detail.pictures.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(detail.pictures.count == 1 ? "Image" : "Images")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.ink)
                ForEach(detail.pictures) { picture in
                    Button { shownPicture = picture.key } label: {
                        // At its own proportions, room kept before it loads.
                        PictureView(key: picture.key, host: model.pictureHost)
                            .aspectRatio(picture.aspect ?? 4 / 3, contentMode: .fit)
                            .clipShape(.rect(cornerRadius: 18, style: .continuous))
                            .frame(maxWidth: .infinity, maxHeight: 520)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Open full screen")
                }
            }
        }
    }

    @ViewBuilder
    private var output: some View {
        // An edit's output only says it was made.
        if kind != .edit || detail.failed, let text = detail.output, !text.isEmpty {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            let hidden = showsAllOutput ? 0 : max(0, lines.count - Self.tailLines)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(kind == .read ? "Contents" : "Output")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.ink)
                    Spacer()
                    if hidden > 0 {
                        Text("Last \(Self.tailLines) of \(lines.count.formatted())")
                            .font(.footnote)
                            .foregroundStyle(.inkSecondary)
                    }
                }
                Text(verbatim: lines.suffix(lines.count - hidden).joined(separator: "\n"))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(detail.failed ? Color.dangerInk : Color.inkSecondary)
                    .textSelection(.enabled)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.surface, in: .rect(cornerRadius: 18, style: .continuous))
                if hidden > 0 {
                    Button("Show All Output") { showsAllOutput = true }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.accent)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .background(.surface, in: .capsule)
                        .buttonStyle(.plain)
                }
            }
        } else if detail.output == nil, detail.state == .running {
            EmptyView()
        }
    }

    private static func text(of value: JSONValue) -> String {
        if let string = value.string { return string }
        return value.compactText
    }
}
