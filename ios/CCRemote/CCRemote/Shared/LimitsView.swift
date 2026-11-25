import CCRemoteCore
import SwiftUI

/// A window of the limits as a small ring, filled as far as it is used: at the bottom of the
/// session list once it is near its end.
struct LimitRing: View {
    let fraction: Double
    let color: Color

    var body: some View {
        ZStack {
            Circle()
                .stroke(.fillMuted, lineWidth: 2.5)
            Circle()
                .trim(from: 0, to: min(max(fraction, 0), 1))
                .stroke(color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 14, height: 14)
        .padding(2)
        .accessibilityHidden(true)
    }
}

/// A thin capsule filled as far as a window is used.
struct LimitBar: View {
    let fraction: Double
    let color: Color

    var body: some View {
        Capsule()
            .fill(.fillMuted)
            .frame(height: 6)
            .overlay(alignment: .leading) {
                GeometryReader { bar in
                    Capsule()
                        .fill(color)
                        .frame(width: max(fraction > 0 ? 4 : 0, bar.size.width * min(max(fraction, 0), 1)))
                }
            }
    }
}

extension LimitWindow {
    /// The accent while there is room; orange from 80%, red from 95%.
    static func color(_ percent: Double) -> Color {
        percent >= 95 ? .danger : percent >= 80 ? .waiting : .accentFill
    }

    /// The window nearest its end, from 80% on; `nil` while there is room.
    static func nearest(in limits: AccountLimits) -> LimitWindow? {
        limits.windows
            .filter { !$0.hasReset() && $0.usedPercent >= 80 }
            .max { $0.usedPercent < $1.usedPercent }
    }

    /// `18:10` today, `пн 14:00` within the week, `1 дек.` further off.
    static func resetText(_ date: Date, now: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) {
            return date.formatted(.dateTime.hour().minute())
        }
        if date.timeIntervalSince(now) < 6 * 24 * 3600 {
            return date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
        }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }

    static func spoken(_ title: String, _ window: LimitWindow, now: Date) -> String {
        if window.hasReset(now: now) { return "\(title): лимит сброшен" }
        let reset = window.resetsAt.map { ", до \(resetText($0, now: now))" } ?? ""
        return "\(title): использовано \(Int(window.usedPercent.rounded())) процентов\(reset)"
    }
}
