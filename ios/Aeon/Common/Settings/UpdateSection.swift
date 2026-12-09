import AeonCore
import SwiftUI

/// How Aeon on the shown Mac, or aeond on the shown server, updates itself from the project's
/// releases, and a newer release installed from here: what `aeond update` does there. The computer
/// keeps the choice for every device connected to it, so it is read from there and set there.
struct UpdateSection: View {
    @Environment(AppModel.self) private var app
    @State private var state: UpdateState?
    @State private var problem: String?
    /// A check or an install asked and not answered yet.
    @State private var isAsking = false

    var body: some View {
        Group {
            Section {
                if let state {
                    LabeledContent("Version", value: state.current)
                    status(of: state)
                    if !state.isUnderWay {
                        Button("Check Now") { ask(check: true) }
                            .disabled(isAsking)
                    }
                } else if problem == nil {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                }
                if let problem {
                    Text(problem)
                        .font(.footnote)
                        .foregroundStyle(.inkSecondary)
                }
            } header: {
                if let host = app.host {
                    host.isMac ? Text("Aeon on \(host.name)") : Text("aeond on \(host.name)")
                }
            }
            if let state {
                Section {
                    Picker(selection: Binding(get: { state.mode }, set: pick)) {
                        ForEach(UpdateMode.allCases, id: \.self) { mode in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(title(mode))
                                Text(detail(mode))
                                    .font(.footnote)
                                    .foregroundStyle(.inkSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .tag(mode)
                        }
                    } label: {
                        Text("Updates")
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } footer: {
                    Text("\(app.host?.name ?? word) keeps this choice for every device connected to it.")
                }
            }
        }
        .task(id: app.currentHostId) { await load() }
        .task(id: state?.isUnderWay == true) { await follow() }
    }

    private var word: String { app.host?.word ?? "Mac" }

    /// Where it stands, and what can be done about it from here.
    @ViewBuilder
    private func status(of state: UpdateState) -> some View {
        if let version = state.installing {
            HStack {
                line(Text("Installing version \(version)…"), detail: Text("The app reconnects once it has restarted."))
                Spacer()
                ProgressView()
            }
        } else if let reason = state.cannot {
            if let version = state.latest {
                line(Text("Version \(version) is out"))
            }
            // The daemon's own words: they name paths and tools, which read the same in any language.
            line(Text("Can't Update Itself"), detail: Text(verbatim: reason.prefix(1).uppercased() + reason.dropFirst()))
        } else if let version = state.latest, state.queued {
            line(Text("Version \(version) is ready"), detail: Text("It installs once nothing runs on \(word)."))
        } else if let version = state.failed {
            HStack {
                line(Text("Version \(version) didn't install"), detail: Text("update.log on \(word) says why."))
                Spacer()
                Button("Try Again") { ask(install: true) }
                    .disabled(isAsking)
            }
        } else if let version = state.latest {
            HStack {
                line(Text("Version \(version) is out"))
                Spacer()
                Button("Install") { ask(install: true) }
                    .disabled(isAsking)
            }
        } else {
            line(Text("Up to Date"), detail: state.checkedAt.map { Text("Checked \($0, format: .relative(presentation: .named))") })
        }
    }

    private func line(_ title: Text, detail: Text? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            title
            if let detail {
                detail
                    .font(.footnote)
                    .foregroundStyle(.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func title(_ mode: UpdateMode) -> String {
        switch mode {
        case .auto: String(localized: "Install Automatically")
        case .check: String(localized: "Only Check")
        case .off: String(localized: "Don't Check")
        }
    }

    private func detail(_ mode: UpdateMode) -> String {
        switch mode {
        case .auto: String(localized: "Checks every six hours and installs a new version once nothing runs.")
        case .check: String(localized: "Checks every six hours; you install a new version here.")
        case .off: String(localized: "Doesn't ask GitHub by itself; Check Now asks once.")
        }
    }

    private func load() async {
        state = nil
        problem = nil
        guard let remote = app.remote else { return }
        do {
            state = try await remote.update()
        } catch {
            problem = error.localizedDescription
        }
    }

    /// Asks again every few seconds while a release is on its way in, until it is: the daemon
    /// restarts as it goes in, and a request fails until it is back.
    private func follow() async {
        while state?.isUnderWay == true {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            if let fresh = try? await app.remote?.update() {
                state = fresh
                problem = nil
            }
        }
    }

    private func ask(check: Bool = false, install: Bool = false) {
        guard let remote = app.remote else { return }
        isAsking = true
        problem = nil
        Task {
            defer { isAsking = false }
            do {
                state = try await remote.update(check: check, install: install)
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    /// Shows the pick at once and sets it there; back to what it has if it refuses.
    private func pick(_ mode: UpdateMode) {
        guard let remote = app.remote, let old = state?.mode else { return }
        state?.mode = mode
        problem = nil
        Task {
            do {
                state = try await remote.update(mode: mode)
            } catch {
                state?.mode = old
                problem = error.localizedDescription
            }
        }
    }
}
