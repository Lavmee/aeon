import SwiftUI
import Translation

/// Settings section for optional on-device thought translation using Apple Translation. Checks
/// whether the needed language pack is installed and triggers the system download sheet if not.
struct ThoughtTranslationSection: View {
    private enum PackStatus: Equatable {
        case checking
        case ready
        case needsDownload(Locale.Language)
        case unsupported
    }

    @State private var availability: PackStatus = .checking
    @State private var downloadConfiguration: TranslationSession.Configuration?
    @State private var isDownloading = false

    private var translation: ThoughtTranslation { ThoughtTranslation.shared }

    var body: some View {
        Section {
            Toggle("Translate Thoughts", isOn: Binding(
                get: { translation.isEnabled },
                set: { enabled in
                    translation.isEnabled = enabled
                    if enabled, case .needsDownload(let source) = availability {
                        requestDownload(from: source)
                    }
                }
            ))
            .disabled(availability == .unsupported && !translation.isEnabled)

            if availability == .unsupported {
                Text("On-device translation isn't available for your language on this device.")
                    .font(.footnote)
                    .foregroundStyle(.inkSecondary)
            } else if translation.isEnabled, case .needsDownload(let source) = availability {
                if isDownloading {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Downloading language pack…")
                            .font(.footnote)
                            .foregroundStyle(.inkSecondary)
                    }
                } else {
                    Button("Download Language Pack") {
                        requestDownload(from: source)
                    }
                }
            }
        } footer: {
            Text("Translates thinking into your language on this device using Apple Translation. Code stays as written, and you can switch any thought back to the original.")
        }
        .task(id: translation.neededSource) {
            await checkAvailability()
        }
        .translationTask(downloadConfiguration, action: Self.makeDownloadAction { [self] in
            await finishDownload()
        })
    }

    nonisolated private static func makeDownloadAction(
        onFinish: @MainActor @Sendable @escaping () async -> Void
    ) -> (_ session: TranslationSession) async -> Void {
        { session in
            do {
                try await session.prepareTranslation()
            } catch {
                // System download failed or was dismissed; availability re-check updates the row.
            }
            await onFinish()
        }
    }

    private func requestDownload(from source: Locale.Language) {
        guard !isDownloading else { return }
        isDownloading = true
        let target = ThoughtTranslation.targetLanguage
        if downloadConfiguration?.source == source && downloadConfiguration?.target == target {
            downloadConfiguration?.invalidate()
        } else {
            downloadConfiguration = TranslationSession.Configuration(source: source, target: target)
        }
    }

    @MainActor
    private func finishDownload() async {
        isDownloading = false
        downloadConfiguration = nil
        await checkAvailability()
        if availability == .ready {
            translation.markLanguageInstalled()
        }
    }

    @MainActor
    private func checkAvailability() async {
        let target = ThoughtTranslation.targetLanguage
        let targetSupported = await ThoughtTranslation.isTargetSupported(target)
        guard targetSupported else {
            availability = .unsupported
            return
        }

        let english = Locale.Language(identifier: "en")
        let source = translation.neededSource ?? english
        if translation.neededSource == nil, ThoughtTranslation.sameLanguage(english, target) {
            availability = .ready
            return
        }

        let status = await Self.pairStatus(from: source, to: target)
        switch status {
        case .installed:
            availability = .ready
        case .supported:
            availability = .needsDownload(source)
        case .unsupported:
            availability = .unsupported
        @unknown default:
            availability = .unsupported
        }
    }

    nonisolated private static func pairStatus(
        from source: Locale.Language,
        to target: Locale.Language
    ) async -> LanguageAvailability.Status {
        await LanguageAvailability().status(from: source, to: target)
    }
}
