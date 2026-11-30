import AeonCore
import SwiftUI

/// Where Claude's permissions, questions and plans in the sessions open on the shown Mac go. The
/// Mac keeps the choice for every device connected to it, so it is read from there and set there.
struct DecisionRouteSection: View {
    @Environment(AppModel.self) private var app
    @State private var route: DecisionRoute?
    @State private var problem: String?

    var body: some View {
        Section {
            if let route {
                Picker(selection: Binding(get: { route }, set: pick)) {
                    ForEach(DecisionRoute.allCases, id: \.self) { option in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title(option))
                            Text(detail(option))
                                .font(.footnote)
                                .foregroundStyle(.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .tag(option)
                    }
                } label: {
                    Text("Where to Answer")
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } else if problem == nil {
                ProgressView()
                    .frame(maxWidth: .infinity)
            }
            if let problem {
                Text(problem)
                    .font(.footnote)
                    .foregroundStyle(.inkSecondary)
            }
        } footer: {
            Text("\(app.host?.name ?? word) keeps this choice for every device connected to it.")
        }
        .task(id: app.currentHostId) { await load() }
    }

    private var word: String { app.host?.word ?? "Mac" }

    private func title(_ option: DecisionRoute) -> String {
        switch option {
        case .whileOpen: String(localized: "While the Session Is Open")
        case .phone: String(localized: "Here First")
        case .mac: String(localized: "On \(word) Only")
        }
    }

    private func detail(_ option: DecisionRoute) -> String {
        switch option {
        case .whileOpen: String(localized: "Permissions, questions and plans come here while the session is open, and to \(word) half a minute after you leave it.")
        case .phone: String(localized: "Here first, with a notification; to \(word) after 3 minutes without an answer.")
        case .mac: String(localized: "They wait on \(word): here you see them and where to answer.")
        }
    }

    private func load() async {
        route = nil
        problem = nil
        guard let remote = app.remote else { return }
        do {
            route = try await remote.decisionRoute()
        } catch {
            problem = error.localizedDescription
        }
    }

    /// Shows the pick at once and sets it on the Mac; back to what the Mac has if it refuses.
    private func pick(_ new: DecisionRoute) {
        let old = route
        route = new
        problem = nil
        guard let remote = app.remote else { return }
        Task {
            do {
                route = try await remote.decisionRoute(set: new)
            } catch {
                route = old
                problem = error.localizedDescription
            }
        }
    }
}
