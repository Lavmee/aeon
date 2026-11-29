import AeonCore
import SwiftUI

/// The subscription's limits in full: each window, how much of it is used, and when it starts
/// over.
struct LimitsScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            if let limits = model.limits {
                Section {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(limits.windows, id: \.kind) { window in
                            LimitDetail(window: window)
                        }
                    }
                    .padding(.vertical, 6)
                } footer: {
                    Text("Updated \(Self.observed(limits.observedAt)). The figures come with Claude's requests on \(model.host?.word ?? "Mac").")
                }
            }
        }
        .navigationTitle("Subscription Limits")
    }

    /// `at 4:05 PM`, or `Nov 25 at 4:05 PM`.
    private static func observed(_ date: Date) -> String {
        let time = date.formatted(.dateTime.hour().minute())
        return Calendar.current.isDateInToday(date) ? String(localized: "at \(time)") : String(localized: "\(date.formatted(.dateTime.day().month(.abbreviated))) at \(time)")
    }
}

/// One window of the limits: its name and how much is used, a bar, and when it starts over.
private struct LimitDetail: View {
    let window: LimitWindow

    var body: some View {
        let reset = window.hasReset()
        let near = window.usedPercent >= 80 && !reset
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(Self.title(window.kind))
                Spacer()
                Text(reset ? "reset" : "\(Int(window.usedPercent.rounded()))%")
                    .fontWeight(near ? .semibold : .regular)
                    .foregroundStyle(near ? (window.usedPercent >= 95 ? Color.dangerInk : Color.waitingInk) : Color.inkSecondary)
                    .monospacedDigit()
            }
            .font(.body)
            LimitBar(fraction: reset ? 0 : window.usedPercent / 100, color: LimitWindow.color(window.usedPercent))
            if let resetsAt = window.resetsAt, !reset {
                Text("Resets \(Self.resetText(resetsAt))")
                    .font(.footnote)
                    .foregroundStyle(.inkSecondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(LimitWindow.spoken(Self.title(window.kind), window, now: .now))
    }

    private static func title(_ kind: String) -> String {
        switch kind {
        case "five_hour": String(localized: "5 Hours")
        case "seven_day": String(localized: "Week")
        case "spend_limit": String(localized: "Spend Limit")
        default: kind
        }
    }

    /// `today at 6:10 PM`, `on Mon, November 30, at 2:00 PM`.
    private static func resetText(_ date: Date) -> String {
        let time = date.formatted(.dateTime.hour().minute())
        if Calendar.current.isDateInToday(date) { return String(localized: "today at \(time)") }
        if Calendar.current.isDateInTomorrow(date) { return String(localized: "tomorrow at \(time)") }
        // Mid-sentence, the weekday is written as the language writes it there: capitalized in
        // English, lowercase in Russian.
        let day = date.formatted(Date.FormatStyle(capitalizationContext: .middleOfSentence).weekday(.abbreviated).day().month(.wide))
        return String(localized: "on \(day), at \(time)")
    }
}
