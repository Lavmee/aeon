import SwiftUI

/// The open session beside its chat, as the desktop app's right pane: Claude's task list, the
/// files its edits changed, and what it left running, commands and agents. Under the chat on the
/// right, out with a swipe to the left or the button in the chat's bar.
struct SessionPanel: View {
    let model: SessionModel
    /// Puts the chat back and opens the changes screen over it.
    let showChanges: () -> Void

    var body: some View {
        let files = FileChanges.group(model.edits)
        let running = model.background.filter { $0.state == .running }
        let ended = model.background.filter { $0.state != .running }
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if !model.plan.isEmpty {
                    section("Задачи", trailing: Text(progress).foregroundStyle(.inkSecondary)) {
                        PlanList(plan: model.plan)
                    }
                }
                if !files.isEmpty {
                    section("Изменения", trailing: DiffLabel.text(model.diffTotal).fontWeight(.semibold)) {
                        FileRows(files: files, open: showChanges)
                    }
                }
                if !running.isEmpty {
                    section("Работают") {
                        TaskRows(tasks: running)
                    }
                }
                if !ended.isEmpty {
                    section("Завершились") {
                        TaskRows(tasks: Array(ended.suffix(Self.endedShown).reversed()))
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .overlay {
            if model.plan.isEmpty, files.isEmpty, model.background.isEmpty {
                EmptyPanel()
            }
        }
        .navigationTitle("Сессия")
        .toolbarTitleDisplayMode(.inlineLarge)
    }

    /// How many ended tasks the panel keeps in view, the latest first.
    private static let endedShown = 8

    /// `3 из 5`, of the task list.
    private var progress: String {
        let done = model.plan.filter { $0.status == .done }.count
        return "\(done) из \(model.plan.count)"
    }

    private func section<Content: View>(_ title: String, trailing: Text? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.inkSecondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if let trailing {
                    trailing
                        .font(.subheadline)
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, 4)
            content()
        }
    }
}

/// The files the session's edits changed, each with its lines added and removed; a tap opens the
/// changes.
private struct FileRows: View {
    let files: [FileChanges]
    let open: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(files.enumerated()), id: \.element.id) { index, file in
                if index > 0 {
                    Divider().padding(.leading, 44)
                }
                Button(action: open) {
                    row(file)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Открыть изменения")
            }
        }
        .background(.surface, in: .rect(cornerRadius: 20, style: .continuous))
    }

    private func row(_ file: FileChanges) -> some View {
        let url = URL(fileURLWithPath: file.path)
        let folder = url.deletingLastPathComponent().relativePath
        return HStack(spacing: 12) {
            Image(systemName: "doc")
                .font(.system(size: 15))
                .foregroundStyle(.inkSecondary)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(url.lastPathComponent)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.ink)
                    .lineLimit(1)
                if !folder.isEmpty, folder != "." {
                    Text(folder)
                        .font(.footnote)
                        .foregroundStyle(.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Self.diff(file.diff)
                .font(.footnote.weight(.semibold))
                .monospacedDigit()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(minHeight: 52)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    /// `+62`, `+14 −2`, `−3`: only the side that changed.
    private static func diff(_ diff: DiffStat) -> Text {
        let added = Text("+\(diff.added)").foregroundStyle(.successInk)
        let removed = Text("−\(diff.removed)").foregroundStyle(.dangerInk)
        switch (diff.added > 0, diff.removed > 0) {
        case (true, true): return Text("\(added) \(removed)")
        case (false, true): return removed
        default: return added
        }
    }
}

/// Commands left running and agents: what each is for, and how it stands.
private struct TaskRows: View {
    let tasks: [BackgroundTask]

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(tasks.enumerated()), id: \.element.id) { index, task in
                if index > 0 {
                    Divider().padding(.leading, 44)
                }
                row(task)
            }
        }
        .background(.surface, in: .rect(cornerRadius: 20, style: .continuous))
    }

    private func row(_ task: BackgroundTask) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: task.kind == .agent ? "person.2" : "apple.terminal")
                .font(.system(size: 14))
                .foregroundStyle(.inkSecondary)
                .frame(width: 20, height: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(task.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.ink)
                    .lineLimit(2)
                if task.kind == .agent {
                    Text(task.detail.map { "Агент · \($0)" } ?? "Агент")
                        .font(.footnote)
                        .foregroundStyle(.inkSecondary)
                        .lineLimit(1)
                } else if let detail = task.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.inkSecondary)
                        .lineLimit(1)
                }
                state(task)
                    .font(.footnote)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func state(_ task: BackgroundTask) -> some View {
        switch task.state {
        case .running:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                if let started = task.started {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text("Работает · \(Self.elapsed(since: started, now: context.date))")
                            .foregroundStyle(.inkSecondary)
                            .monospacedDigit()
                    }
                } else {
                    Text("Работает")
                        .foregroundStyle(.inkSecondary)
                }
            }
        case .done:
            Label {
                Text(Self.ended("Готово", task)).foregroundStyle(.inkSecondary)
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.success)
            }
        case .failed:
            Label(Self.ended(task.exitCode.map { "Ошибка, код \($0)" } ?? "Ошибка", task), systemImage: "exclamationmark.circle.fill")
                .foregroundStyle(.dangerInk)
        case .stopped:
            Label(Self.ended("Остановлена", task), systemImage: "stop.circle")
                .foregroundStyle(.inkSecondary)
        }
    }

    /// `Готово · 1 мин 05 с`: how it ended, and how long it took when the transcript dates it.
    private static func ended(_ word: String, _ task: BackgroundTask) -> String {
        guard let started = task.started, let ended = task.ended else { return word }
        let seconds = max(1, Int(ended.timeIntervalSince(started).rounded()))
        let took = seconds < 60 ? "\(seconds) с"
            : seconds < 3600 ? String(format: "%d мин %02d с", seconds / 60, seconds % 60)
            : String(format: "%d ч %02d мин", seconds / 3600, seconds % 3600 / 60)
        return "\(word) · \(took)"
    }

    /// `0:42`, `12:05`, `1:02:10`.
    private static func elapsed(since start: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(start))
        return Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}

/// Nothing to show yet: what the panel will hold.
private struct EmptyPanel: View {
    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "sidebar.right")
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(.inkSecondary)
                .frame(width: 64, height: 64)
                .background(.surface, in: .rect(cornerRadius: 18, style: .continuous))
                .accessibilityHidden(true)
            Text("Пока пусто")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.ink)
                .padding(.top, 20)
            Text("Здесь будут задачи Claude, изменённые файлы, фоновые команды и агенты.")
                .font(.subheadline)
                .foregroundStyle(.inkSecondary)
                .multilineTextAlignment(.center)
                .padding(.top, 8)
        }
        .padding(.horizontal, 28)
        .accessibilityElement(children: .combine)
    }
}
