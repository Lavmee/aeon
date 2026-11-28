import SwiftUI

/// What the app is built from and under which licenses: Aeon's own, and those of the Rust crates
/// its core links. `Licenses.json` is written by `scripts/licenses.py` from `Cargo.lock`; the iOS
/// workflow fails while it lags behind.
struct LicenseCatalog: Decodable, Sendable {
    struct Component: Decodable, Sendable, Hashable, Identifiable {
        let name: String
        let version: String
        /// The license as its authors name it, an SPDX expression: `MIT OR Apache-2.0`.
        let license: String
        let url: String?
        /// Keys into `texts`: the same text is kept once for every crate that ships it.
        let texts: [String]

        var id: String { "\(name) \(version)" }
    }

    let app: Component
    let components: [Component]
    let texts: [String: String]

    static let bundled: LicenseCatalog? = Bundle.main.url(forResource: "Licenses", withExtension: "json")
        .flatMap { try? Data(contentsOf: $0) }
        .flatMap { try? JSONDecoder().decode(LicenseCatalog.self, from: $0) }

    /// The component's license texts, one after another.
    func text(of component: Component) -> String {
        component.texts.compactMap { texts[$0] }.joined(separator: "\n\n\n")
    }
}

/// Settings › Licenses: Aeon's license, then every library of the core with its own.
struct LicensesScreen: View {
    @State private var query = ""
    private let catalog = LicenseCatalog.bundled

    var body: some View {
        Form {
            if let catalog {
                if query.isEmpty {
                    Section {
                        NavigationLink {
                            LicenseTextScreen(component: catalog.app, text: catalog.text(of: catalog.app))
                        } label: {
                            row(name: "Aeon", detail: String(localized: "MIT or Apache-2.0"))
                        }
                    } footer: {
                        Text("Aeon is free and open source: you can use, change and share it under either of the two licenses.")
                    }
                }
                Section {
                    ForEach(found(in: catalog)) { component in
                        NavigationLink {
                            LicenseTextScreen(component: component, text: catalog.text(of: component))
                        } label: {
                            row(name: component.name, detail: "\(component.version) · \(component.license)")
                        }
                    }
                } header: {
                    Text("Core Libraries · \(catalog.components.count)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.inkSecondary)
                        .textCase(nil)
                } footer: {
                    if query.isEmpty {
                        Text("The app's core is built from these Rust libraries: the link to the Mac, encryption, the protocol. The license texts are as their authors released them.")
                    }
                }
            } else {
                // The file goes into every build; without it the build itself is broken.
                Text("The license list didn't make it into this build.")
                    .foregroundStyle(.inkSecondary)
            }
        }
        .navigationTitle("Licenses")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Library or license")
    }

    private func found(in catalog: LicenseCatalog) -> [LicenseCatalog.Component] {
        let words = query.trimmingCharacters(in: .whitespaces)
        guard !words.isEmpty else { return catalog.components }
        return catalog.components.filter { $0.name.localizedCaseInsensitiveContains(words) || $0.license.localizedCaseInsensitiveContains(words) }
    }

    private func row(name: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name)
                .foregroundStyle(.ink)
            Text(detail)
                .font(.footnote)
                .foregroundStyle(.inkSecondary)
        }
        .padding(.vertical, 2)
    }
}

/// One component's license, to read and to copy from.
private struct LicenseTextScreen: View {
    let component: LicenseCatalog.Component
    let text: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(component.version.isEmpty ? component.license : "\(component.version) · \(component.license)")
                        .foregroundStyle(.inkSecondary)
                    if let link = component.url, let url = URL(string: link) {
                        Link(link.replacingOccurrences(of: "https://", with: ""), destination: url)
                            .lineLimit(1)
                    }
                }
                .font(.subheadline)
                Text(Self.reflowed(text))
                    .font(.footnote)
                    .foregroundStyle(.ink)
                    .textSelection(.enabled)
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle(component.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    /// License files are wrapped at about 80 columns, which on a phone breaks every line twice: a
    /// wrapped paragraph runs on as one, for the screen to wrap. Short lines (copyright holders, a
    /// list of names) and headings underlined with dashes keep their breaks.
    static func reflowed(_ text: String) -> String {
        text.components(separatedBy: "\n\n").map { paragraph in
            let lines = paragraph.split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            let underlined = lines.contains { line in line.count >= 3 && line.allSatisfy { "-=*_#".contains($0) } }
            let wrapped = lines.count > 1 && lines.dropLast().allSatisfy { $0.count >= 50 }
            return wrapped && !underlined ? lines.joined(separator: " ") : lines.joined(separator: "\n")
        }
        .joined(separator: "\n\n")
    }
}
