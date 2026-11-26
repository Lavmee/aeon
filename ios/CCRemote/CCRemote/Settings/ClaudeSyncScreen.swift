import CCRemoteCore
import SwiftUI

/// Claude Code between two paired machines: from where to where, one way or both, and which
/// projects' memory, skills, mods and settings go. What differs is read from both at once; what is
/// picked is kept for the pair, and may be synced by itself whenever the app opens.
struct ClaudeSyncScreen: View {
    @Environment(AppModel.self) private var model
    @State private var fromId: String?
    @State private var toId: String?
    @State private var setup = ClaudeSyncSetup()
    /// The pair `setup` is of: another pair brings its own.
    @State private var setupPair: String?
    @State private var plan: ClaudeSyncPlan?
    @State private var hosts: (RemoteHost, RemoteHost)?
    @State private var loadError: String?
    @State private var isSyncing = false
    @State private var result: String?

    private var from: PairedHost? { model.hosts.first { $0.id == fromId } }
    private var to: PairedHost? { model.hosts.first { $0.id == toId } }

    /// What the plan is read again for: the pair and the direction.
    private struct Look: Equatable {
        let from: String?
        let to: String?
        let direction: ClaudeSyncPlan.Direction
    }

    var body: some View {
        Form {
            Section {
                Picker("Откуда", selection: $fromId) {
                    ForEach(model.hosts) { host in Text(host.name).tag(Optional(host.id)) }
                }
                Picker("Куда", selection: $toId) {
                    ForEach(model.hosts.filter { $0.id != fromId }) { host in Text(host.name).tag(Optional(host.id)) }
                }
                Button("Поменять местами", systemImage: "arrow.up.arrow.down") {
                    (fromId, toId) = (toId, fromId)
                }
                Picker("Направление", selection: $setup.direction) {
                    Text("Только туда").tag(ClaudeSyncPlan.Direction.oneWay)
                    Text("В обе стороны").tag(ClaudeSyncPlan.Direction.twoWay)
                }
                .pickerStyle(.segmented)
            } footer: {
                Text(setup.direction == .oneWay
                     ? "Новее на \(from?.word ?? "первом") — едет туда; новее там — остаётся."
                     : "Каждая сторона получает то, что у другой новее. Ничего не удаляется.")
            }

            if let loadError {
                Section { Text(loadError).foregroundStyle(.errorInk) }
            } else if let plan {
                ForEach(ClaudeSyncPlan.Item.Kind.allCases, id: \.self) { kind in
                    let items = plan.items.filter { $0.kind == kind }
                    if !items.isEmpty {
                        Section {
                            ForEach(items) { item in row(item) }
                        } header: {
                            Text(Self.title(kind))
                        } footer: {
                            if let note = Self.note(kind) { Text(note) }
                        }
                    }
                }
                if plan.items.isEmpty {
                    Section { Text("Ни памяти, ни скиллов, ни модов, ни настроек на \(from?.word ?? "Mac")") .foregroundStyle(.inkSecondary) }
                }
            } else {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Смотрю, что есть на \(from?.word ?? "…") и \(to?.word ?? "…")")
                            .foregroundStyle(.inkSecondary)
                    }
                }
            }

            Section {
                Toggle("При открытии приложения", isOn: $setup.auto)
            } footer: {
                Text(autoFooter)
            }

            Section {
                Button {
                    Task { await sync() }
                } label: {
                    HStack {
                        Text(pickedCount > 0 ? "Синхронизировать (\(pickedCount))" : "Синхронизировать")
                        Spacer()
                        if isSyncing { ProgressView() }
                    }
                }
                .disabled(isSyncing || pickedCount == 0 || hosts == nil)
            } footer: {
                if let result { Text(result) }
            }
        }
        .navigationTitle("Синхронизация Claude")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: choosePair)
        .onChange(of: fromId) { _, from in
            if from == toId { toId = model.hosts.first { $0.id != from }?.id }
        }
        .task(id: Look(from: fromId, to: toId, direction: setup.direction)) {
            await load()
        }
        .onChange(of: setup) { _, setup in
            guard let fromId, let toId else { return }
            setup.save(from: fromId, to: toId)
            var pairs = ClaudeSyncSetup.autoPairs.filter { !($0.from == fromId && $0.to == toId) }
            if setup.auto { pairs.append((fromId, toId)) }
            ClaudeSyncSetup.autoPairs = pairs
        }
    }

    private func row(_ item: ClaudeSyncPlan.Item) -> some View {
        Toggle(isOn: Binding(get: { item.canSync && setup.isPicked(item) }, set: { setup.picked[item.id] = $0 })) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .foregroundStyle(.ink)
                Text(item.detail)
                    .font(.footnote)
                    .foregroundStyle(.inkSecondary)
            }
        }
        .disabled(!item.canSync || isSyncing)
    }

    private var pickedCount: Int { plan.map { setup.pickedIds(in: $0).count } ?? 0 }

    private var autoFooter: String {
        var text = "Выбранное синхронизируется само, когда Aeon открывается, не чаще раза в 15 минут."
        if setup.auto, let at = setup.lastRunAt, let last = setup.lastResult {
            text += " Последний раз \(at.formatted(date: .omitted, time: .shortened)): \(last)"
        }
        return text
    }

    /// The pair shown last, else this Mac to the first other machine.
    private func choosePair() {
        guard fromId == nil else { return }
        let ids = Set(model.hosts.map(\.id))
        if let last = ClaudeSyncSetup.lastPair, ids.contains(last.from), ids.contains(last.to) {
            fromId = last.from
            toId = last.to
        } else {
            fromId = model.currentHostId ?? model.hosts.first?.id
            toId = model.hosts.first { $0.id != fromId }?.id
        }
    }

    private func load() async {
        guard let from, let to else { return }
        let pair = from.id + "|" + to.id
        if setupPair != pair {
            setupPair = pair
            let stored = ClaudeSyncSetup.load(from: from.id, to: to.id)
            if stored.direction != setup.direction {
                // The look changes with it: this one ends and the next reads with the pair's direction.
                setup = stored
                return
            }
            setup = stored
        }
        ClaudeSyncSetup.lastPair = (from.id, to.id)
        plan = nil
        hosts = nil
        loadError = nil
        do {
            let (plan, ra, rb) = try await ClaudeSyncRun.plan(from: from, to: to, direction: setup.direction, app: model)
            guard !Task.isCancelled else { return }
            self.plan = plan
            hosts = (ra, rb)
        } catch {
            guard !Task.isCancelled else { return }
            loadError = "Не удалось спросить \(from.word) и \(to.word): \(error.localizedDescription)"
        }
    }

    private func sync() async {
        guard let plan, let hosts, let from, let to else { return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            let outcome = try await plan.run(setup.pickedIds(in: plan), a: hosts.0, b: hosts.1)
            result = ClaudeSyncRun.describe(outcome, from: from, to: to)
            setup.lastRunAt = .now
            setup.lastResult = result
            // What it is now on both sides.
            await load()
        } catch {
            result = "Не получилось: \(error.localizedDescription)"
        }
    }

    private static func title(_ kind: ClaudeSyncPlan.Item.Kind) -> String {
        switch kind {
        case .memory: "Память проектов"
        case .skill: "Скиллы"
        case .mod: "Моды"
        case .setting: "Настройки"
        }
    }

    private static func note(_ kind: ClaudeSyncPlan.Item.Kind) -> String? {
        switch kind {
        case .memory: "Проекты узнаются по git remote: склонируйте проект туда, и его память поедет. MEMORY.md сливается построчно."
        case .skill: nil
        case .mod: "Ставятся из того же маркетплейса; маркетплейс-папка — из клона того же репозитория."
        case .setting: "Ключи settings.json целиком. В них бывают пути, поэтому по умолчанию выключены."
        }
    }
}
