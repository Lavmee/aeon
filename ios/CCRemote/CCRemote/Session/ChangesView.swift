import SwiftUI

/// What the session's edits changed, file by file: each file's edits in the order they were made,
/// their lines kept, removed and added, numbered when the Mac tells the numbers. A tap on a line
/// writes Claude a comment on it.
struct ChangesView: View {
    let model: SessionModel
    @State private var commenting: Commented?
    @State private var comment = ""

    /// A line someone is commenting on.
    private struct Commented: Identifiable {
        let path: String
        let line: String
        /// Its number in the file, when known.
        let number: Int?
        var id: String { "\(path)\n\(number ?? 0)\n\(line)" }

        /// `scripts/build.sh:12`, or the path alone.
        var place: String { number.map { "\(path):\($0)" } ?? path }
    }

    var body: some View {
        let files = FileChanges.group(model.edits)
        let total = DiffStat(added: files.reduce(0) { $0 + $1.diff.added }, removed: files.reduce(0) { $0 + $1.diff.removed })
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(files) { file in
                    FileDiffCard(file: file) { line in
                        comment = ""
                        commenting = Commented(path: file.path, line: line.text, number: line.new ?? line.old)
                    }
                }
                if !files.isEmpty {
                    Label("Нажмите на строку, чтобы оставить комментарий: он уйдёт Claude сообщением с файлом и номером строки.", systemImage: "text.bubble")
                        .font(.footnote)
                        .foregroundStyle(.inkSecondary)
                        .padding(.horizontal, 4)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(.chatPage)
        .overlay {
            if files.isEmpty {
                ContentUnavailableView("Изменений нет", systemImage: "doc.text", description: Text("Здесь будут правки Claude в файлах."))
            }
        }
        .navigationTitle("Изменения")
        .navigationSubtitle(Text("\(files.count) \(Russian.plural(files.count, "файл", "файла", "файлов")) · \(DiffLabel.text(total))"))
        .navigationBarTitleDisplayMode(.inline)
        .alert("Комментарий к строке", isPresented: Binding(get: { commenting != nil }, set: { if !$0 { commenting = nil } }), presenting: commenting) { target in
            TextField("Что поправить?", text: $comment, axis: .vertical)
            Button("Отмена", role: .cancel) {}
            Button("Отправить") {
                let text = comment.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return }
                let quoted = target.line.trimmingCharacters(in: .whitespaces)
                let place = target.number.map { "\(target.path), строка \($0) (`\(quoted)`)" } ?? "\(target.path), строка `\(quoted)`"
                model.send("\(place):\n\(text)")
                model.showsChanges = false
            }
        } message: { target in
            Text(verbatim: "\(target.place)\n\(target.line.trimmingCharacters(in: .whitespaces))")
        }
    }
}

/// One file's edits, in the order they were made: each numbered as the file was then, so they are
/// shown one after another rather than as one diff.
struct FileChanges: Identifiable {
    let path: String
    var edits: [FileEdit]
    var diff: DiffStat

    var id: String { path }

    /// The edits by file, in the order the files were first changed.
    static func group(_ edits: [FileEdit]) -> [FileChanges] {
        var files: [FileChanges] = []
        for edit in edits {
            let diff = DiffStat(edit.hunks)
            if let index = files.firstIndex(where: { $0.path == edit.path }) {
                files[index].edits.append(edit)
                files[index].diff = DiffStat(added: files[index].diff.added + diff.added, removed: files[index].diff.removed + diff.removed)
            } else {
                files.append(FileChanges(path: edit.path, edits: [edit], diff: diff))
            }
        }
        return files
    }
}

/// A file's card: its name and folder, its lines added and removed, and the edits' lines.
private struct FileDiffCard: View {
    let file: FileChanges
    let onComment: (FileEdit.Line) -> Void

    /// A long new file shows its start; the rest is on the Mac.
    private static let maxLines = 400

    /// Each hunk, with the edit it is of when the file had several.
    private var hunks: [(edit: Int, first: Bool, hunk: FileEdit.Hunk)] {
        file.edits.enumerated().flatMap { offset, edit in
            edit.hunks.enumerated().map { (offset + 1, $0.offset == 0, $0.element) }
        }
    }

    var body: some View {
        let hunks = hunks
        VStack(alignment: .leading, spacing: 0) {
            header
            ForEach(Array(hunks.enumerated()), id: \.offset) { index, item in
                if let title = title(of: item, at: index) {
                    Text(title)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.inkSecondary)
                        .lineLimit(1)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        // A shape, not a color: in the card a color takes the card's rounded corners.
                        .background(Rectangle().fill(Color.fillMuted))
                        .accessibilityLabel(spokenTitle(of: item))
                }
                let numbered = item.hunk.hasNumbers
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(item.hunk.lines.prefix(Self.maxLines).enumerated()), id: \.offset) { _, line in
                        LineRow(line: line, numbered: numbered, before: !item.hunk.isNewFile) { onComment(line) }
                    }
                }
                .padding(.vertical, 4)
            }
            let total = hunks.reduce(0) { $0 + $1.hunk.lines.count }
            let hidden = total - hunks.reduce(0) { $0 + min($1.hunk.lines.count, Self.maxLines) }
            if hidden > 0 {
                Text("…ещё \(hidden) \(Russian.plural(hidden, "строка", "строки", "строк"))")
                    .font(.footnote)
                    .foregroundStyle(.inkSecondary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
            }
        }
        .padding(.bottom, 8)
        .background(.surface, in: .rect(cornerRadius: 20, style: .continuous))
        .clipShape(.rect(cornerRadius: 20, style: .continuous))
    }

    /// Over a hunk: `@@ -5,8 +5,11 @@`, `Новый файл`, and which edit it is of when there were several.
    /// A hunk without numbers is told from the one before by a gap alone.
    private func title(of item: (edit: Int, first: Bool, hunk: FileEdit.Hunk), at index: Int) -> String? {
        let several = file.edits.count > 1
        let what = item.hunk.isNewFile ? "Новый файл · \(item.hunk.lines.count) \(Russian.plural(item.hunk.lines.count, "строка", "строки", "строк"))"
            : item.hunk.header
        let edit = several && item.first ? "Правка \(item.edit)" : nil
        let parts = [edit, what].compactMap { $0 }
        if parts.isEmpty { return index > 0 ? "⋯" : nil }
        return parts.joined(separator: " · ")
    }

    private func spokenTitle(of item: (edit: Int, first: Bool, hunk: FileEdit.Hunk)) -> String {
        if item.hunk.isNewFile { return "Новый файл" }
        guard let start = item.hunk.newStart else { return file.edits.count > 1 ? "Правка \(item.edit)" : "Следующая правка" }
        return "\(file.edits.count > 1 ? "Правка \(item.edit), " : "")строки с \(start) по \(start + max(item.hunk.newCount - 1, 0))"
    }

    private var header: some View {
        let url = URL(fileURLWithPath: file.path)
        let folder = url.deletingLastPathComponent().relativePath
        return HStack(spacing: 10) {
            Image(systemName: "doc")
                .font(.system(size: 16))
                .foregroundStyle(.inkSecondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(url.lastPathComponent)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.ink)
                if !folder.isEmpty, folder != "." {
                    Text(folder)
                        .font(.footnote)
                        .foregroundStyle(.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            DiffLabel.text(file.diff)
                .font(.subheadline.weight(.semibold))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .accessibilityElement(children: .combine)
    }
}

/// A line of a diff: its numbers before and after the edit, its sign, its text, on green or red.
private struct LineRow: View {
    let line: FileEdit.Line
    /// The hunk's lines have numbers: the columns for them are there, empty where a side has none.
    let numbered: Bool
    /// The file was there before the edit: a column for its old numbers. A new file has none.
    var before = true
    let onTap: () -> Void

    var body: some View {
        // A tap rather than a button: a button rounds the band of each line.
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            if numbered {
                if before { number(line.old) }
                number(line.new)
            }
            Text(sign)
                .foregroundStyle(line.kind == .added ? Color.successInk : Color.dangerInk)
                .frame(width: numbered ? 14 : 22)
            Text(verbatim: line.text.isEmpty ? " " : line.text)
                .foregroundStyle(.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
                .multilineTextAlignment(.leading)
        }
        .font(.system(size: 12, design: .monospaced))
        .padding(.trailing, 12)
        .padding(.vertical, 1)
        .frame(minHeight: 20)
        .background(Rectangle().fill(background))
        .contentShape(.rect)
        .onTapGesture(perform: onTap)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\((line.new ?? line.old).map { "Строка \($0), " } ?? "")\(spoken): \(line.text)")
        .accessibilityHint("Оставить комментарий")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onTap() }
    }

    private func number(_ value: Int?) -> some View {
        Text(value.map(String.init) ?? "")
            .foregroundStyle(.inkSecondary)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(width: 30, alignment: .trailing)
    }

    private var sign: String {
        switch line.kind {
        case .kept: " "
        case .added: "+"
        case .removed: "−"
        }
    }

    private var spoken: String {
        switch line.kind {
        case .kept: "без изменений"
        case .added: "добавлено"
        case .removed: "удалено"
        }
    }

    private var background: Color {
        switch line.kind {
        case .kept: .clear
        case .added: .diffAdded
        case .removed: .diffRemoved
        }
    }
}
