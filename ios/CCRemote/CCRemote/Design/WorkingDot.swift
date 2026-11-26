import SwiftUI

/// Claude at work: a dot that breathes, where a spinner would turn. Quieter beside text, and the
/// same everywhere something runs: the session in the list, the step under way, the plan's line.
struct WorkingDot: View {
    /// The dot's width; it sits in a column of `column` points, as icons beside it do.
    var size: CGFloat = 10
    var column: CGFloat = 15
    /// It breathes only where it can be seen.
    var isActive = true
    /// What VoiceOver says of it where nothing beside it does; otherwise it is left out.
    var label: String?

    var body: some View {
        Image(systemName: "circle.fill")
            .font(.system(size: size))
            .foregroundStyle(.ink)
            .symbolEffect(.breathe.pulse.wholeSymbol, options: .repeat(.continuous), isActive: isActive)
            .frame(width: column)
            .accessibilityHidden(label == nil)
            .accessibilityLabel(label ?? "")
    }
}
