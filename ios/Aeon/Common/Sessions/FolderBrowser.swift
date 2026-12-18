import AeonCore
import SwiftUI

/// Chooses a working folder on the paired computer. Nothing changes in the composer until Choose.
struct FolderBrowser: View {
    let host: RemoteHost
    let hostName: String
    let inWorkspaces: Bool
    let pick: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var path: String?
    @State private var names: [String]?
    @State private var failure: String?
    @State private var query = ""
    @State private var showHidden = false
    @State private var typing = false
    @State private var typedPath = ""
    @State private var request = UUID()

    init(host: RemoteHost, hostName: String, inWorkspaces: Bool, initialFolder: String?, pick: @escaping (String) -> Void) {
        self.host = host
        self.hostName = hostName
        self.inWorkspaces = inWorkspaces
        self.pick = pick
        _path = State(initialValue: initialFolder)
    }

    private var title: Text {
        inWorkspaces ? Text("Workspace on \(hostName)") : Text("Folder on \(hostName)")
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                location
                Divider()
                contents
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle(title)
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Choose") {
                        if let path { choose(path) }
                    }
                    .disabled(names == nil)
                }
            }
            .searchable(text: $query, prompt: "Search")
            .alert("Enter a Path…", isPresented: $typing) {
                TextField("/Users/…", text: $typedPath)
                    .typedAsIs()
                Button("Cancel", role: .cancel) {}
                Button("Choose") { choose(typedPath) }
                    .disabled(!typedPath.hasPrefix("/"))
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 540, minHeight: 420, idealHeight: 520)
        #endif
        .task(id: request) {
            do {
                let listing = try await host.folders(at: path)
                try Task.checkCancellation()
                path = listing.path
                names = listing.folders.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            } catch {
                guard !Task.isCancelled else { return }
                failure = error.localizedDescription
            }
        }
    }

    private var location: some View {
        HStack(spacing: 12) {
            Button("Parent Folder", systemImage: "arrow.up") {
                if let path { open((path as NSString).deletingLastPathComponent) }
            }
            .disabled(path == nil || path == "/")
            .macShortcut(.upArrow, modifiers: .command)
            VStack(alignment: .leading, spacing: 2) {
                if let path {
                    Text(verbatim: (path as NSString).lastPathComponent)
                        .font(.headline)
                    Text(verbatim: path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .truncationMode(.head)
                } else {
                    Text("Home Folder")
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Home Folder", systemImage: "house") { open(nil) }
            Menu {
                Toggle("Show Hidden Folders", isOn: $showHidden)
                Button("Enter a Path…", systemImage: "keyboard", action: enterPath)
            } label: {
                Label("Folder", systemImage: "ellipsis.circle")
            }
            .menuOrder(.fixed)
            .menuIndicator(.hidden)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(.horizontal)
        .padding(.vertical, 12)
    }

    @ViewBuilder private var contents: some View {
        if let failure {
            ContentUnavailableView {
                Label("Can’t Open Folder", systemImage: "folder.badge.questionmark")
            } description: {
                Text(verbatim: failure)
            } actions: {
                Button("Retry") { open(path) }
                Button("Enter a Path…", action: enterPath)
            }
        } else if let names, let path {
            let visible = names.filter { (showHidden || !$0.hasPrefix(".")) && (query.isEmpty || $0.localizedStandardContains(query)) }
            if visible.isEmpty {
                if query.isEmpty {
                    ContentUnavailableView("No Subfolders", systemImage: "folder")
                } else {
                    ContentUnavailableView.search(text: query)
                }
            } else {
                List(visible, id: \.self) { name in
                    Button {
                        open((path as NSString).appendingPathComponent(name))
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "folder.fill")
                                .foregroundStyle(.accent)
                            Text(verbatim: name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Image(systemName: "chevron.forward")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 5)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.plain)
            }
        } else {
            ProgressView()
        }
    }

    private func open(_ folder: String?) {
        path = folder
        names = nil
        failure = nil
        query = ""
        request = UUID()
    }

    private func enterPath() {
        typedPath = path ?? ""
        typing = true
    }

    private func choose(_ folder: String) {
        pick(folder)
        dismiss()
    }
}
