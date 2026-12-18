import AppKit
import SwiftUI

/// Control-Center-style popover for the menu bar app, keeping only active harnesses and frequent
/// actions at the top level while tucking device management and rare daemon settings into subpages.
struct MenuPopoverView: View {
    private enum Page {
        case main
        case devices
        case settings
    }

    let controller: DaemonController

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow

    @State private var page: Page = .main
    @State private var confirmingRevokeId: String?

    var body: some View {
        Group {
            switch page {
            case .main:
                mainPage
            case .devices:
                devicesPage
            case .settings:
                settingsPage
            }
        }
        .frame(width: 316)
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { proxy in
            WindowSizeFitter(size: proxy.size)
        })
        .onDisappear {
            resetNavigation()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            resetNavigation()
        }
    }

    private func resetNavigation() {
        page = .main
        confirmingRevokeId = nil
    }

    // MARK: - Main Page

    private var mainPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection
            bannersSection

            Divider()
                .padding(.vertical, 6)

            agentsSection

            if let running = controller.status?.running, !running.isEmpty {
                Divider()
                    .padding(.vertical, 6)
                runningSection(running)
            }

            Divider()
                .padding(.vertical, 6)

            connectionsSection

            Divider()
                .padding(.vertical, 6)

            footerSection
        }
        .padding(10)
    }

    private var headerSection: some View {
        HStack(spacing: 10) {
            statusIndicator
                .frame(width: 12, height: 12)

            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: controller.status?.hostName ?? "Aeon")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)

                subtitleText
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 4)

            IconHoverButton(systemName: "gearshape", help: String(localized: "Settings")) {
                page = .settings
            }
            .overlay(alignment: .topTrailing) {
                if hasUpdateFailure {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 6, height: 6)
                        .offset(x: -2, y: 2)
                }
            }
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private var statusIndicator: some View {
        switch controller.phase {
        case .starting:
            ProgressView()
                .controlSize(.mini)
        case .stopped:
            Circle()
                .fill(Color.secondary.opacity(0.45))
                .frame(width: 8, height: 8)
        case .failed:
            Circle()
                .fill(Color.red)
                .frame(width: 8, height: 8)
        case .external, .running:
            if let status = controller.status {
                Circle()
                    .fill(status.online ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
            } else {
                ProgressView()
                    .controlSize(.mini)
            }
        }
    }

    @ViewBuilder
    private var subtitleText: some View {
        switch controller.phase {
        case .starting:
            Text("Starting…")
        case .stopped:
            Text("Stopped")
        case .failed(let reason):
            Text("Error: \(reason)")
        case .external, .running:
            if let status = controller.status {
                if controller.phase == .external {
                    HStack(spacing: 0) {
                        status.online ? Text("Online") : Text("Local network only")
                        Text(" · outside the app")
                    }
                } else {
                    status.online ? Text("Online") : Text("Local network only")
                }
            } else if controller.phase == .external {
                Text("Running outside the app")
            } else {
                Text("Starting…")
            }
        }
    }

    @ViewBuilder
    private var bannersSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            if case .failed(let reason) = controller.phase {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: reason)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .lineLimit(3)
                    HStack(spacing: 6) {
                        Button("Open Log") { openLogFromPopover() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        Button("Restart Daemon") { controller.restart() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            } else if controller.phase == .stopped {
                HStack(spacing: 8) {
                    Text("Stopped")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button("Start Daemon") { controller.start() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }

            if let error = controller.actionError {
                HStack(alignment: .top, spacing: 6) {
                    Text(verbatim: "⚠︎ \(error)")
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .lineLimit(3)
                    Spacer(minLength: 4)
                    Button {
                        controller.clearActionError()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(8)
                .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            }

            if let installing = controller.status?.update?.installing {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Updating to \(installing)…")
                        .font(.system(size: 11, weight: .medium))
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            } else if let latest = controller.status?.update?.latest {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(Color.accentColor)
                    Text("Update to \(latest)")
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button("Update") {
                        Task { await controller.installUpdate() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private var agentsSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionTitle("Agents")

            antigravityRow
            codexRow
            dshRow
            claudeRow
        }
    }

    private var antigravityRow: some View {
        let enabled = controller.isAgentEnabled("antigravity")
        let plugin = controller.antigravity
        let hosted = controller.hostedAgent("antigravity")

        return VStack(alignment: .leading, spacing: 4) {
            agentHeaderRow(id: "antigravity", title: "Antigravity", color: .agentAntigravity, enabled: enabled)

            if enabled {
                if plugin.installing {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("Adding Aeon to Antigravity…")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.leading, 21)
                } else if plugin.state == .missing || plugin.state == .outdated {
                    pluginActionRow(
                        title: plugin.state == .missing ? String(localized: "Add Plugin") : String(localized: "Update Plugin")
                    ) {
                        plugin.install()
                    }
                } else if let hosted, hosted.connected {
                    hostedStatusRow(working: hosted.busy > 0)
                }

                if let error = plugin.error {
                    errorSubline(error)
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
    }

    private var codexRow: some View {
        let enabled = controller.isAgentEnabled("codex")
        return VStack(alignment: .leading, spacing: 4) {
            agentHeaderRow(id: "codex", title: "Codex", color: .agentCodex, enabled: enabled)
            if enabled {
                let desktop = controller.codex
                if let hosted = controller.hostedAgent("codex"), hosted.connected {
                    hostedStatusRow(working: hosted.busy > 0, label: desktop.shared ? nil : "Codex CLI")
                    if desktop.running && !desktop.shared {
                        Text("Queue messages in open Desktop chats")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .padding(.leading, 21)
                    }
                } else if !desktop.starting {
                    Text("Waiting for Codex CLI")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 21)
                }
                if desktop.shared {
                    Text("Desktop on shared server")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 21)
                } else if desktop.waiting || desktop.starting {
                    HStack {
                        if desktop.waiting {
                            Text("Quit Desktop to reconnect it")
                        } else {
                            ProgressView().controlSize(.mini)
                            Text("Starting…")
                        }
                        Button("Cancel") { desktop.cancel() }.controlSize(.small)
                    }
                    .font(.system(size: 11))
                    .padding(.leading, 21)
                } else if desktop.available {
                    pluginActionRow(title: desktop.running
                        ? String(localized: "Reopen with Aeon after Quit")
                        : String(localized: "Open Desktop with Aeon")) {
                        desktop.open(controller)
                    }
                }
                if let error = desktop.error { errorSubline(error) }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
    }

    private var dshRow: some View {
        let enabled = controller.isAgentEnabled("dsh")
        let harness = controller.harness
        let hosted = controller.hostedAgent("dsh")

        return VStack(alignment: .leading, spacing: 4) {
            agentHeaderRow(id: "dsh", title: "DeepSeek Harness", color: .agentDsh, enabled: enabled)

            if enabled {
                if harness.installing {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("Adding Aeon to DeepSeek Harness…")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.leading, 21)
                } else {
                    switch harness.state {
                    case .missing:
                        pluginActionRow(title: String(localized: "Add Plugin")) {
                            harness.install()
                        }
                    case .outdated:
                        pluginActionRow(title: String(localized: "Update Plugin")) {
                            harness.install()
                        }
                    case .unopened:
                        Text("Open DeepSeek Harness once to add Aeon to it")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .padding(.leading, 21)
                    case .absent, .current:
                        if let hosted, hosted.connected {
                            hostedStatusRow(working: hosted.busy > 0)
                        }
                    }
                }

                if let error = harness.error {
                    errorSubline(error)
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
    }

    private var claudeRow: some View {
        let enabled = controller.isAgentEnabled("claude")
        let desktop = controller.status?.desktop ?? []

        return VStack(alignment: .leading, spacing: 4) {
            agentHeaderRow(id: "claude", title: "Claude Code", color: .agentClaude, enabled: enabled)

            if enabled {
                if !desktop.isEmpty {
                    let working = desktop.filter(\.busy).count
                    Group {
                        if working > 0 {
                            Text("Claude sessions reached: \(desktop.count), working: \(working)")
                        } else {
                            Text("Claude sessions reached: \(desktop.count)")
                        }
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 21)
                }

                if controller.isDaemonManaged || hasClaudePath {
                    HStack(spacing: 6) {
                        Text(verbatim: claudeLabel)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Spacer(minLength: 4)

                        if controller.isDaemonManaged {
                            if controller.claudeOverride != nil {
                                Button("Auto") {
                                    controller.resetClaude()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }

                            Button("Choose…") {
                                dismiss()
                                Task { @MainActor in
                                    controller.chooseClaude()
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                    .padding(.leading, 21)
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
    }

    private func agentHeaderRow(id: String, title: String, color: Color, enabled: Bool) -> some View {
        HStack(spacing: 10) {
            AgentSwatch(color: color, enabled: enabled)
            Text(verbatim: title)
                .font(.system(size: 13))
                .foregroundStyle(enabled ? .primary : .secondary)
            Spacer(minLength: 4)
            Toggle(isOn: Binding(
                get: { controller.isAgentEnabled(id) },
                set: { on in Task { await controller.setAgent(id, enabled: on) } }
            )) {
                Text(verbatim: title)
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
        }
    }

    private func pluginActionRow(title: String, action: @escaping () -> Void) -> some View {
        HStack {
            Button(title, action: action)
                .buttonStyle(.bordered)
                .controlSize(.small)
            Spacer(minLength: 0)
        }
        .padding(.leading, 21)
    }

    private func hostedStatusRow(working: Bool, label: String? = nil) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(Color.green)
                .frame(width: 5, height: 5)
            if let label {
                Text(verbatim: label)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Group {
                if working {
                    Text("Working")
                } else {
                    Text("Connected")
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
        .padding(.leading, 21)
    }

    private func errorSubline(_ message: String) -> some View {
        Text(verbatim: "⚠︎ \(message)")
            .font(.system(size: 11))
            .foregroundStyle(.red)
            .lineLimit(2)
            .padding(.leading, 21)
    }

    private func runningSection(_ running: [DaemonStatus.Run]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionTitle(Text("Running Now (\(running.count))"))
            ForEach(running) { run in
                Text(verbatim: "▶ \(URL(fileURLWithPath: run.cwd).lastPathComponent) — \(run.device)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
            }
        }
    }

    private var connectionsSection: some View {
        let devices = controller.status?.devices ?? []
        let connectedCount = devices.filter(\.connected).count

        return VStack(alignment: .leading, spacing: 2) {
            PopoverRow {
                page = .devices
            } content: {
                Image(systemName: "laptopcomputer.and.iphone")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                Text("Devices")
                    .font(.system(size: 13))
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    if connectedCount > 0 {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 6, height: 6)
                        Text(verbatim: "\(connectedCount)·\(devices.count)")
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text(verbatim: "\(devices.count)")
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }

            PopoverRow(disabled: controller.status == nil) {
                startPairingFromPopover()
            } content: {
                Image(systemName: "qrcode")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                Text("Pair a Phone…")
                    .font(.system(size: 13))
                Spacer(minLength: 0)
            }
        }
    }

    private var footerSection: some View {
        HStack {
            FooterHoverButton {
                openLogFromPopover()
            } content: {
                Text("Open Log")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            FooterHoverButton {
                controller.stop()
                NSApp.terminate(nil)
            } content: {
                HStack(spacing: 4) {
                    Text("Quit")
                        .font(.system(size: 12))
                    Text(verbatim: "⌘Q")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
            }
            .keyboardShortcut("q")
        }
    }

    // MARK: - Devices Page

    private var devicesPage: some View {
        let devices = (controller.status?.devices ?? []).sorted { lhs, rhs in
            if lhs.connected != rhs.connected { return lhs.connected && !rhs.connected }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        return VStack(alignment: .leading, spacing: 0) {
            SubpageHeader(title: Text("Devices")) {
                confirmingRevokeId = nil
                page = .main
            } trailing: {
                IconHoverButton(systemName: "qrcode", help: String(localized: "Pair a Phone")) {
                    startPairingFromPopover()
                }
                .disabled(controller.status == nil)
            }

            Divider()
                .padding(.vertical, 6)

            if devices.isEmpty {
                Text("No paired devices")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 20)
            } else if devices.count > 5 {
                ScrollView {
                    deviceListContent(devices)
                }
                .frame(maxHeight: 260)
            } else {
                deviceListContent(devices)
            }
        }
        .padding(10)
    }

    private func deviceListContent(_ devices: [DaemonStatus.Device]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(devices) { device in
                deviceRow(device)
            }
        }
    }

    private func deviceRow(_ device: DaemonStatus.Device) -> some View {
        HStack(spacing: 8) {
            Circle()
                .strokeBorder(device.connected ? Color.green : Color.secondary.opacity(0.45), lineWidth: 1.5)
                .background(Circle().fill(device.connected ? Color.green : Color.clear))
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(verbatim: device.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if device.isThisMac {
                        Text("This Mac")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.primary.opacity(0.08), in: Capsule())
                    }
                }

                HStack(spacing: 0) {
                    Text(device.connected ? "Connected now" : "Offline")
                    Text(verbatim: " · \(device.id.prefix(12))…")
                }
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 4)

            if confirmingRevokeId == device.id {
                HStack(spacing: 4) {
                    Button("Remove", role: .destructive) {
                        Task {
                            await controller.revoke(device)
                            confirmingRevokeId = nil
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.mini)

                    Button {
                        confirmingRevokeId = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help("Cancel")
                }
            } else {
                IconHoverButton(systemName: "trash", help: String(localized: "Remove Device")) {
                    confirmingRevokeId = device.id
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
    }

    // MARK: - Settings Page

    private var settingsPage: some View {
        let update = controller.status?.update

        return VStack(alignment: .leading, spacing: 0) {
            SubpageHeader(title: Text("Settings")) {
                page = .main
            } trailing: {
                if let version = controller.status?.version {
                    Text("Version \(version)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            Divider()
                .padding(.vertical, 6)

            HStack {
                Text("Open at Login")
                    .font(.system(size: 13))
                Spacer(minLength: 4)
                Toggle(isOn: Binding(
                    get: { controller.launchAtLogin },
                    set: { controller.setLaunchAtLogin($0) }
                )) {
                    Text("Open at Login")
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)

            Divider()
                .padding(.vertical, 6)

            VStack(alignment: .leading, spacing: 6) {
                SectionTitle("Updates")

                HStack {
                    Text("Update Automatically")
                        .font(.system(size: 13))
                    Spacer(minLength: 4)
                    Toggle(isOn: Binding(
                        get: { controller.updatesAutomatically },
                        set: { on in Task { await controller.setUpdatesAutomatically(on) } }
                    )) {
                        Text("Update Automatically")
                    }
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                }
                .padding(.horizontal, 6)

                HStack(spacing: 8) {
                    if let installing = update?.installing {
                        ProgressView()
                            .controlSize(.mini)
                        Text("Updating to \(installing)…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    } else if let latest = update?.latest {
                        Button("Update to \(latest)") {
                            Task { await controller.installUpdate() }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    } else {
                        Button("Check for Updates") {
                            Task { await controller.checkForUpdates() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Spacer(minLength: 4)

                        if controller.upToDate {
                            Text("Up to date")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 6)

                if let failed = update?.failed, update?.installing == nil {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("The update to \(failed) didn’t go through")
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                        Button("Open Update Log") {
                            dismiss()
                            controller.revealUpdateLog()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    .padding(.horizontal, 6)
                }
            }
            .disabled(update == nil)
            .opacity(update == nil ? 0.5 : 1)

            Divider()
                .padding(.vertical, 6)

            VStack(alignment: .leading, spacing: 6) {
                SectionTitle("Daemon")

                if controller.phase == .external {
                    Text("Running outside the app")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)

                    HStack {
                        Button("Open Log") { openLogFromPopover() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 6)
                } else {
                    HStack(spacing: 8) {
                        Button("Open Log") { openLogFromPopover() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                        Spacer(minLength: 4)

                        if controller.phase == .stopped {
                            Button("Start Daemon") { controller.start() }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                        } else {
                            Button("Restart Daemon") { controller.restart() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 6)
                }
            }
        }
        .padding(10)
    }

    // MARK: - Helpers

    private var hasUpdateFailure: Bool {
        controller.status?.update?.failed != nil && controller.status?.update?.installing == nil
    }

    private var hasClaudePath: Bool {
        let bin = controller.status?.claudeBin ?? ""
        return !bin.isEmpty || controller.claudeOverride != nil
    }

    private var claudeLabel: String {
        let path = (controller.status?.claudeBin).flatMap { $0.isEmpty ? nil : $0 } ?? controller.claudeOverride
        guard let path else { return String(localized: "automatic") }
        if path.contains("/Claude/claude-code/") { return String(localized: "from the Claude app") }
        return path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }

    private func startPairingFromPopover() {
        dismiss()
        Task { @MainActor in
            await controller.beginPairing()
            openWindow(id: PairingView.windowID)
            NSApp.activate()
        }
    }

    private func openLogFromPopover() {
        dismiss()
        controller.revealLog()
    }
}

// MARK: - Components

/// Resizes the `MenuBarExtra` panel to fit SwiftUI's current page while keeping its top edge
/// anchored below the menu bar.
private struct WindowSizeFitter: NSViewRepresentable {
    let size: CGSize

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        guard size.width > 0, size.height > 0 else { return }
        let size = self.size
        Task { @MainActor in
            guard let window = view.window else { return }
            let target = window.frameRect(forContentRect: NSRect(origin: .zero, size: size)).size
            let current = window.frame
            guard abs(current.width - target.width) > 0.5 || abs(current.height - target.height) > 0.5 else { return }
            let frame = NSRect(
                x: current.origin.x,
                y: current.maxY - target.height,
                width: target.width,
                height: target.height
            )
            window.setFrame(frame, display: true)
        }
    }
}

private struct SectionTitle: View {
    let text: Text

    init(_ key: LocalizedStringKey) {
        self.text = Text(key)
    }

    init(_ text: Text) {
        self.text = text
    }

    var body: some View {
        text
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.bottom, 2)
    }
}

private struct AgentSwatch: View {
    let color: Color
    let enabled: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 2.5)
            .fill(color)
            .frame(width: 9, height: 9)
            .opacity(enabled ? 1 : 0.32)
            .accessibilityHidden(true)
    }
}

private struct PopoverRow<Content: View>: View {
    var disabled = false
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                content()
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(hovering && !disabled ? Color.primary.opacity(0.08) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .onHover { hovering = $0 }
    }
}

private struct FooterHoverButton<Content: View>: View {
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            content()
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(hovering ? Color.primary.opacity(0.08) : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct IconHoverButton: View {
    let systemName: String
    let help: String
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(hovering ? Color.primary.opacity(0.08) : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { hovering = $0 }
    }
}

private struct SubpageHeader<Trailing: View>: View {
    let title: Text
    let backAction: () -> Void
    @ViewBuilder let trailing: () -> Trailing

    @State private var hoveringBack = false

    var body: some View {
        HStack(spacing: 6) {
            Button(action: backAction) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(hoveringBack ? Color.primary.opacity(0.08) : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hoveringBack = $0 }

            title
                .font(.system(size: 13, weight: .semibold))

            Spacer(minLength: 4)

            trailing()
        }
        .padding(.horizontal, 2)
    }
}

// MARK: - Colors

private extension Color {
    static var agentClaude: Color { adaptive(light: 0xC2603D, dark: 0xE8916B) }
    static var agentCodex: Color { adaptive(light: 0x077F55, dark: 0x59DAA8) }
    static var agentDsh: Color { adaptive(light: 0x0B8C98, dark: 0x36C6D1) }
    static var agentAntigravity: Color { adaptive(light: 0x5B5BD6, dark: 0x8E8EF8) }

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1
            )
        })
    }
}
